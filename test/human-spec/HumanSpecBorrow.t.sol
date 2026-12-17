// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapFlowData,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_FEE_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFees } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { UniPoolPairTicks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "../integration/UniPoolPairWallSwapMatrixFixture.t.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { netStorageWrites } from "../utils/StateDiff.sol";

abstract contract HumanSpecBorrowFixture is UniPoolPairWallSwapMatrixFixture {
    struct FeeRead {
        uint256 fees;
        int256 ownerless;
        uint256 booked;
    }

    struct Opened {
        bool ok;
        LoanId id;
        uint128 collateral;
        uint256 paid;
        bytes4 err;
        bytes ret;
    }

    struct Split {
        uint256 loans;
        uint256 borrowed;
        uint256 paid;
        uint256 swapOut;
        uint256 worstBps;
        uint256 worstAt;
        uint256 unquotable;
        uint256 reserve;
        uint256 compared;
    }

    struct Series {
        uint256[] borrowed;
        uint256[] paid;
        uint256 n;
        uint256 compared;
    }

    struct SeriesTally {
        uint256 sides;
        uint256 worst;
        uint256 sidesWithAnAdvantage;
        uint256 loansCompared;
    }

    struct YieldBack {
        bool ok;
        uint256 posted;
        uint256 atTheRepay;
        uint256 atTheUnlend;
        uint256 lentGot;
        uint256 plainGot;
    }

    struct ZeroRatio {
        bool ok;
        uint256 reserve;
        Levels before;
        Levels oneLend;
        Levels twoLends;
        Levels plain;
    }

    struct LimitRun {
        int24 tick;
        uint32 tickBps;
        uint32 rangeBps;
        uint256 reservesPart;
        Levels set;
        Levels depth;
        Levels lent;
    }

    struct Example {
        uint256[6] tick;
        uint256[6] group;
        uint256[6] borrowable;
    }

    struct RateCurve {
        uint256 base;
        uint256 optimal;
        uint256 top;
        uint256 ceiling;
        uint256 optimalPointBps;
    }

    struct RateRead {
        uint256 debt;
        uint256 cap;
        uint256 rate;
    }

    struct InBlock {
        uint256 buy0;
        uint256 sell0;
        uint256 spot0;
        uint256 spot1;
        uint256 spot1Up;
        uint256 pushedIn;
    }

    struct Flow {
        bool ok;
        uint256 netIn;
        uint256 out;
    }

    struct Frontier {
        int24 live;
        int24 bandOnly;
        uint256 closedByThePoolPrice;
        uint256 lendingPrice;
    }

    struct Climb {
        uint256 reads;
        uint256 readsPastTheReservesPart;
        bool reachedTheTop;
        uint256 rateAtHalf;
        uint256 rateAtTheTop;
        uint256 borrowableBpsOfTheReserve;
    }

    struct Carried {
        uint256 cap;
        uint256 rate;
        uint256 multiplier;
        uint256 paid;
        bool repaid;
    }

    struct Trip {
        bool ok;
        uint256 collateralCost;
        uint256 debtCost;
        uint256 gasBorrow;
        uint256 gasRepay;
    }

    struct Lev {
        bool ok;
        bytes32 pairState;
        uint256 pairWrites;
        bytes32 swapData;
        bytes32 fills;
        uint256 fillCount;
        bytes32 loanData;
        uint256 swapOut;
        uint256 swapFee;
    }

    struct Book {
        uint256 paid;
        uint256 received;
        uint256 borrowed;
        uint256 collateral;
        bytes32 ticks;
        bytes32 loans;
    }

    struct Knobs {
        uint16 groups;
        uint16 penaltyBps;
        uint24 lpFeePips;
        uint24 protocolFeePips;
        uint24 outFeePips;
        uint64 feeGamma;
        uint24 utilizationPips;
        int16 tickBuffer;
        uint32 perTickBps;
        uint32 perRangeBps;
        uint16 rangeSize;
        uint16 borrowLimitBps;
        uint16 lendBorrowBps;
        uint32 lendFactorBps;
        uint16 lendShareBps;
        uint24 loanFeePips0;
        uint24 loanFeePips1;
        uint24 interestCutPips;
        uint16 optimalPointBps;
        uint32 rateBaseBps;
        uint32 rateOptimalBps;
        uint32 rateAddBps;
        uint64 priceDecay;
        uint16 toleranceBps;
    }

    struct Shift {
        bool ok;
        uint256 amount;
        uint256 held;
        uint256 moved;
        uint256 fresh;
        uint256 paid;
        uint256 received;
    }

    struct Levels {
        uint256 cap;
        uint256 onTick;
        uint256 inRange;
    }

    struct GroupFill {
        bool ok;
        int24 first;
        int24 next;
        uint256 lowestReading;
        uint256 highestReading;
        uint256 blindTicks;
        uint256 borrowed;
        uint256 leftAtTheLastTick;
        uint256 mostLeftOnATick;
        uint256 probesPastTheLimits;
        int24 probeTick;
        bytes4 probeErr;
        uint256 pushed;
        uint256 pushLoans;
        uint256 pushedAgain;
        uint256 borrowedInTheEnd;
    }

    struct Blocking {
        uint256 burnBefore;
        uint256 unlendBefore;
        uint256 collateralBefore;
        uint256 debtBefore;
        uint256 feesBefore;
        uint256 n;
        uint256 borrowed;
        uint256 locked;
        uint256 fees;
        uint256 burnDuring;
        uint256 unlendDuring;
        uint256 heldCost;
        uint256 collateralCost;
        uint256 debtCost;
    }

    uint16 internal constant K_FEES = 1;
    uint16 internal constant K_BUFFER = 2;
    uint16 internal constant K_LIMITS = 4;
    uint16 internal constant K_RATIOS = 8;
    uint16 internal constant K_LOAN_FEE = 16;
    uint16 internal constant K_INTEREST = 32;
    uint16 internal constant K_BAND = 64;
    uint16 internal constant GUARD_OFF = type(uint16).max;

    bytes internal constant CMD_FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant CMD_SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant CMD_TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant CMD_SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant CMD_BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0B2);
    address internal carol = address(0xCA201);
    address internal theBorrower = address(0xADA);

    string internal why;
    Knobs internal knobs;
    Knobs internal lateKnobs;
    bool internal knobsRefused;
    uint16 internal shiftPenaltyBps = 4000;
    bool internal shiftAway;
    uint16 internal probePenaltyBps = 2750;
    uint256 internal raiseWad = 0.12e18;
    uint256 internal raisedMinimum;
    bool internal splitRaised;
    string internal splitTag;
    uint256 internal worstGroupSpread;
    uint256 internal worstGroupSpreadOverItsWidth;
    InBlock internal lastInBlock;
    Frontier internal lastFrontier0;
    Frontier internal lastFrontier1;
    Flow internal lastBuyer;
    Flow internal lastSeller;
    uint256 internal limitTickWad = 0.2e18;
    uint16 internal limitLendShareBps = 10_000;
    uint16 internal carriedRatioBps = 5000;
    uint16 internal carriedShareBps = 6000;

    function _loopShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        s_ = Shape({
            tier: i % CURVES == 9 ? 100 : 10_000,
            curve: i % CURVES,
            fee: uint8(i % 4),
            decimals0: decimals[i % 5][0],
            decimals1: decimals[i % 5][1]
        });
    }

    function _sideName(Shape memory s, bool isToken0) internal view returns (string memory name_) {
        name_ = string.concat(_shapeName(s), isToken0 ? ", borrows token0" : ", borrows token1");
    }

    function _everySide(
        function(Shape memory, bool) internal returns (bool) rule,
        string memory name,
        uint256 extra,
        uint256 atLeast
    ) internal {
        uint256 ran;
        for (uint256 i; i < CURVES + extra; ++i) {
            Shape memory s = i < CURVES ? _loopShape(i) : _seededShape(uint256(keccak256(abi.encode(name, i))));
            for (uint256 d; d < 2; ++d) {
                why = "";
                uint256 root = vm.snapshotState();
                bool ok = rule(s, d == 0);
                string memory reason = why;
                vm.revertToState(root);
                console2.log(
                    string.concat(
                        ok ? "RAN|" : "SKIPPED|",
                        name,
                        "|",
                        _sideName(s, d == 0),
                        bytes(reason).length == 0 ? "" : string.concat("|", reason)
                    )
                );
                if (ok) ++ran;
            }
        }
        console2.log(string.concat("CENSUS|", name), ran, 2 * (CURVES + extra));
        assertGe(ran, atLeast, "the rule is exercised across the matrix");
    }

    function _open(Shape memory s, bool raisedCaps, bool farLoan) internal {
        delete cellTicks;
        (token0, token1) = _orderedTokens(s.decimals0, s.decimals1);
        (uint128 g0, uint128 g1) = _genesis();
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = _matrixCurve(s.curve);
        if (s.fee == DYNAMIC_FEE) (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = (140_000, 23e14);
        if (s.fee == UTILIZATION_FEE) config.fees.utilizationFeeMaxPips = 90_000;
        if (s.fee == MAKER_FEE) (config.fees.makerFeeLentPips, config.fees.makerFeeNonLentPips) = (300_000, 500_000);
        int256 minBuffer = int256(factory.minTickBuffer(s.tier, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), s.tier, g0, g1, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        if (raisedCaps) factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairList());
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, _pairList());
        _leaveGenesis();
        _fund(theLender);
        _fund(bob);
        _fund(carol);
        _fund(theBorrower);
        knobsRefused = false;
        _applyKnobs(knobs);
        if (farLoan && _farLoanTickOnTheGrid()) _borrowFar();
    }

    function _farLoanTickOnTheGrid() internal returns (bool onGrid_) {
        (,, int24 maxTick,) = _p().getTickGrid();
        onGrid_ = _frontier(true) + _ticksFor(0.4e18) < maxTick;
    }

    function _applyKnobs(Knobs memory k) internal {
        if (k.groups != 0 && !_setKnobs(k)) knobsRefused = true;
    }

    function _setKnobs(Knobs memory k) internal returns (bool ok_) {
        if (k.groups & K_FEES != 0 && !_setPenaltyAndFees(k)) return false;
        if (k.groups & K_BUFFER != 0 && !_setBuffer(k.tickBuffer)) return false;
        if (k.groups & K_LIMITS != 0 && !_setLimits(k)) return false;
        if (k.groups & K_RATIOS != 0 && !_setRatios(k)) return false;
        if (k.groups & K_LOAN_FEE != 0 && !_setLoanFees(k.loanFeePips0, k.loanFeePips1)) return false;
        if (k.groups & K_INTEREST != 0 && !_setInterest(k)) return false;
        if (k.groups & K_BAND != 0 && !_setBand(k.toleranceBps, k.priceDecay)) return false;
        ok_ = true;
    }

    function _setPenaltyAndFees(Knobs memory k) internal returns (bool ok_) {
        IUniPoolPair[] memory list = _pairList();
        (,, uint24 burn) = _p().getFeesPips();
        try factory.setUtilizationFee(0, 10_000, list) { }
        catch {
            return false;
        }
        try factory.setDynamicFee(0, 0, list) { }
        catch {
            return false;
        }
        try factory.setFees(1, 0, burn, 0, 0, 0, 0, list) { }
        catch {
            return false;
        }
        try factory.setLiquidationPenaltyBps(k.penaltyBps, list) { }
        catch {
            return false;
        }
        try factory.setFees(k.lpFeePips, k.protocolFeePips, burn, 0, 0, 0, 0, list) { }
        catch {
            return false;
        }
        if (k.feeGamma != 0) {
            try factory.setDynamicFee(k.outFeePips, k.feeGamma, list) { }
            catch {
                return false;
            }
        }
        if (k.utilizationPips != 0) {
            try factory.setUtilizationFee(k.utilizationPips, 10_000, list) { }
            catch {
                return false;
            }
        }
        ok_ = true;
    }

    function _setBuffer(int16 buffer) internal returns (bool ok_) {
        try factory.setTickBuffer(buffer, _pairList()) {
            ok_ = true;
        } catch { }
    }

    function _setLimits(Knobs memory k) internal returns (bool ok_) {
        try factory.setMaxBorrowPerTickAndRange(k.perTickBps, k.perRangeBps, _pairList()) { }
        catch {
            return false;
        }
        if (k.rangeSize != 0 && !_setRangeSize(k.rangeSize)) return false;
        ok_ = true;
    }

    function _setRangeSize(uint16 size) internal returns (bool ok_) {
        try factory.setTickRangeSize(size, _pairList()) { }
        catch {
            return false;
        }
        (uint64 lnBase,,, uint16 rangeSize) = _p().getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        ok_ = true;
    }

    function _bothTokens() internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](2);
        tokens_[0] = PairToken({ pair: _p(), isToken0: true });
        tokens_[1] = PairToken({ pair: _p(), isToken0: false });
    }

    function _oneToken(bool isToken0) internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: _p(), isToken0: isToken0 });
    }

    function _setRatios(Knobs memory k) internal returns (bool ok_) {
        try factory.setBorrowLimitBps(k.borrowLimitBps, _pairList()) { }
        catch {
            return false;
        }
        try factory.setLendBorrowBps(k.lendBorrowBps, _pairList()) { }
        catch {
            return false;
        }
        try factory.setLendFactor(k.lendFactorBps, _bothTokens()) { }
        catch {
            return false;
        }
        if (k.lendShareBps != 0) {
            _lendShare(true, k.lendShareBps);
            _lendShare(false, k.lendShareBps);
        }
        ok_ = true;
    }

    function _lendShare(bool isToken0, uint256 shareBps) internal returns (uint256 lent_) {
        uint256 amount = uint256(_p().getMaxLendAssets(isToken0)) * shareBps / 10_000;
        if (amount < _minAmount(isToken0)) return 0;
        vm.prank(theLender);
        try pair.lendAssets(isToken0, uint128(amount), address(0)) {
            lent_ = amount;
        } catch { }
    }

    function _setLoanFees(uint24 pips0, uint24 pips1) internal returns (bool ok_) {
        try factory.setProtocolLoanFeePips(pips0, _oneToken(true)) { }
        catch {
            return false;
        }
        try factory.setProtocolLoanFeePips(pips1, _oneToken(false)) {
            ok_ = true;
        } catch { }
    }

    function _setInterest(Knobs memory k) internal returns (bool ok_) {
        InterestParams memory params = InterestParams({
            protocolInterestFeePips: k.interestCutPips,
            optimalPointBps: k.optimalPointBps,
            interestRateBaseBps: k.rateBaseBps,
            interestRateOptimalBps: k.rateOptimalBps,
            interestRateAddBps: k.rateAddBps
        });
        try factory.setInterestRates(params, _bothTokens()) {
            ok_ = true;
        } catch { }
    }

    function _minBufferAt(uint16 toleranceBps, uint64 priceDecay) internal view returns (uint256 need_) {
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.fees.lpSwapFeePips, config.fees.protocolSwapFeePips,) = _p().getFeesPips();
        (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = _p().getDynamicFeeParams();
        (config.fees.utilizationFeeMaxPips,) = _p().getUtilizationFee();
        config.curve.swapPriceToleranceBps = toleranceBps;
        config.curve.priceDecay = priceDecay;
        need_ = factory.minTickBuffer(factory.getPairTier(address(pair)), config);
    }

    function _setBand(uint16 toleranceBps, uint64 priceDecay) internal returns (bool ok_) {
        uint256 need = _minBufferAt(toleranceBps, priceDecay);
        if (need > uint256(uint16(type(int16).max))) return false;
        if (uint256(int256(_p().getTickBuffer())) < need && !_setBuffer(int16(uint16(need)))) return false;
        try factory.setPriceDecay(priceDecay, _pairList()) { }
        catch {
            return false;
        }
        try factory.setSwapPriceToleranceBps(toleranceBps, _pairList()) {
            ok_ = true;
        } catch { }
    }

    function _kFees(uint16 penaltyBps, uint24 lpFeePips, uint24 protocolFeePips)
        internal
        pure
        returns (Knobs memory k_)
    {
        k_.groups = K_FEES;
        (k_.penaltyBps, k_.lpFeePips, k_.protocolFeePips) = (penaltyBps, lpFeePips, protocolFeePips);
    }

    function _kDynamic(Knobs memory k, uint24 outFeePips, uint64 feeGamma) internal pure returns (Knobs memory k_) {
        (k.outFeePips, k.feeGamma) = (outFeePips, feeGamma);
        k_ = k;
    }

    function _kUtilization(Knobs memory k, uint24 utilizationPips) internal pure returns (Knobs memory k_) {
        k.utilizationPips = utilizationPips;
        k_ = k;
    }

    function _kBuffer(Knobs memory k, int16 tickBuffer) internal pure returns (Knobs memory k_) {
        k.groups |= K_BUFFER;
        k.tickBuffer = tickBuffer;
        k_ = k;
    }

    function _kLimits(Knobs memory k, uint32 perTickBps, uint32 perRangeBps, uint16 rangeSize)
        internal
        pure
        returns (Knobs memory k_)
    {
        k.groups |= K_LIMITS;
        (k.perTickBps, k.perRangeBps, k.rangeSize) = (perTickBps, perRangeBps, rangeSize);
        k_ = k;
    }

    function _kRatios(
        Knobs memory k,
        uint16 borrowLimitBps,
        uint16 lendBorrowBps,
        uint32 lendFactorBps,
        uint16 lendShareBps
    ) internal pure returns (Knobs memory k_) {
        k.groups |= K_RATIOS;
        (k.borrowLimitBps, k.lendBorrowBps, k.lendFactorBps, k.lendShareBps) =
        (borrowLimitBps, lendBorrowBps, lendFactorBps, lendShareBps);
        k_ = k;
    }

    function _kLoanFee(Knobs memory k, uint24 pips0, uint24 pips1) internal pure returns (Knobs memory k_) {
        k.groups |= K_LOAN_FEE;
        (k.loanFeePips0, k.loanFeePips1) = (pips0, pips1);
        k_ = k;
    }

    function _kInterest(
        Knobs memory k,
        uint24 cutPips,
        uint16 optimalPointBps,
        uint32 baseBps,
        uint32 optimalBps,
        uint32 addBps
    ) internal pure returns (Knobs memory k_) {
        k.groups |= K_INTEREST;
        (k.interestCutPips, k.optimalPointBps, k.rateBaseBps, k.rateOptimalBps, k.rateAddBps) =
        (cutPips, optimalPointBps, baseBps, optimalBps, addBps);
        k_ = k;
    }

    function _kBand(Knobs memory k, uint16 toleranceBps, uint64 priceDecay) internal pure returns (Knobs memory k_) {
        k.groups |= K_BAND;
        (k.toleranceBps, k.priceDecay) = (toleranceBps, priceDecay);
        k_ = k;
    }

    function _none() internal pure returns (Knobs memory k_) { }

    function _everySideAt(
        function(Shape memory, bool) internal returns (bool) rule,
        Knobs memory early,
        Knobs memory late,
        string memory name,
        bool tenCurves,
        uint256 atLeast
    ) internal returns (uint256 ran_) {
        knobs = early;
        lateKnobs = late;
        uint256 total;
        for (uint256 i; i < CURVES; ++i) {
            if (!tenCurves && i != 0 && i != 4 && i != 9) continue;
            for (uint256 d; d < 2; ++d) {
                Shape memory s = _loopShape(i);
                why = "";
                uint256 root = vm.snapshotState();
                bool ok = rule(s, d == 0);
                string memory reason = why;
                bool refused = knobsRefused;
                vm.revertToState(root);
                assertFalse(refused, string.concat(name, ": the factory takes the settings"));
                console2.log(
                    string.concat(
                        ok ? "RAN|" : "SKIPPED|",
                        name,
                        "|",
                        _sideName(s, d == 0),
                        bytes(reason).length == 0 ? "" : string.concat("|", reason)
                    )
                );
                if (ok) ++ran_;
                ++total;
            }
        }
        delete knobs;
        delete lateKnobs;
        console2.log(string.concat("CENSUS|", name), ran_, total);
        assertGe(ran_, atLeast, string.concat(name, ": the rule is exercised across the matrix"));
    }

    function _fuzzCensus(string memory key, bool ran) internal {
        string memory slot = string.concat("HSB_", key, knobsRefused ? "_REFUSED" : ran ? "_RAN" : "_SKIPPED");
        vm.setEnv(slot, vm.toString(vm.envOr(slot, uint256(0)) + 1));
        console2.log(
            string.concat("FUZZ-CENSUS|", key, "|ran, skipped, settings refused"),
            vm.envOr(string.concat("HSB_", key, "_RAN"), uint256(0)),
            vm.envOr(string.concat("HSB_", key, "_SKIPPED"), uint256(0)),
            vm.envOr(string.concat("HSB_", key, "_REFUSED"), uint256(0))
        );
    }

    function _fund(address who) internal {
        token0.mint(who, 1e12 * _unit(true));
        token1.mint(who, 1e12 * _unit(false));
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _collat(bool isToken0) internal view returns (MockERC20Flex token_) {
        token_ = isToken0 ? token1 : token0;
    }

    function _debtToken(bool isToken0) internal view returns (MockERC20Flex token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _borrowed(bool isToken0) internal view returns (uint256 borrowed_) {
        borrowed_ = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _debt(bool isToken0) internal view returns (uint256 debt_) {
        int128 fronted = _p().getFrontedYield(isToken0);
        debt_ = _borrowed(isToken0) + (fronted > 0 ? uint256(uint128(fronted)) : 0);
    }

    function _cap(bool isToken0) internal view returns (uint256 cap_) {
        cap_ = _p().getSideCap(isToken0);
    }

    function _headroom(bool isToken0) internal view returns (uint256 headroom_) {
        headroom_ = FixedPointMathLib.zeroFloorSub(_cap(isToken0), _debt(isToken0));
    }

    function _reserve(bool isToken0) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0 ? r0 : r1;
    }

    function _minAmount(bool isToken0) internal view returns (uint256 min_) {
        (uint128 m0, uint128 m1) = _p().getMinTokenAmounts();
        min_ = isToken0 ? m0 : m1;
    }

    function _smallAmount(bool isToken0) internal view returns (uint256 amount_) {
        amount_ = FixedPointMathLib.max(3 * _minAmount(isToken0) + 1, _reserve(isToken0) / 100_003);
    }

    function _multiplier(bool isToken0) internal view returns (uint256 multiplier_) {
        multiplier_ = isToken0 ? _p().getInterestMultiplier0() : _p().getInterestMultiplier1();
    }

    function _protocolFees(bool isToken0) internal view returns (uint256 fees_) {
        (uint256 f0, uint256 f1) = _p().getAccumulatedProtocolFees();
        fees_ = isToken0 ? f0 : f1;
    }

    function _tickPrice(int24 tick, bool isToken0, bool up) internal view returns (uint256 price_) {
        price_ = _p().calcPriceAtTick(tick, _multiplier(isToken0), RAY, up);
    }

    function _frontier(bool isToken0) internal returns (int24 tick_) {
        tick_ = _lendTick(isToken0) + _p().getTickBuffer();
    }

    function _rooms(int24 tick, bool isToken0) internal view returns (uint256 onTick_, uint256 inRange_) {
        try _p().getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            (onTick_, inRange_) = (onTick, inRange);
        } catch { }
    }

    function _room(int24 tick, bool isToken0) internal view returns (uint256 room_) {
        (uint256 onTick, uint256 inRange) = _rooms(tick, isToken0);
        room_ = FixedPointMathLib.min(onTick, inRange);
    }

    function _loan(LoanId id) internal view returns (LoanInfo memory loan_) {
        loan_ = LoanBook.getLoan(_p(), id);
    }

    function _active(LoanId id) internal view returns (bool active_) {
        active_ = LoanBook.getIsLoanActive(_p(), id);
    }

    function _tickHash(int24 tick, bool isToken0) internal view returns (bytes32 hash_) {
        uint232 version = _p().getTickVersion(tick, isToken0);
        TickData memory data = isToken0 ? _p().getTickData0(tick, version) : _p().getTickData1(tick, version);
        hash_ = keccak256(abi.encode(data));
    }

    function _quoteIn(bool isToken0, uint256 amountOut) internal returns (bool ok_, uint256 amountIn_) {
        try quoter.simulateAmountIn(address(pair), address(_collat(isToken0)), uint128(amountOut)) returns (
            uint128 amountIn, uint128
        ) {
            (ok_, amountIn_) = (true, amountIn);
        } catch { }
    }

    function curveAloneIn(UniPoolPairSwap.SwapInfo memory info, uint128 amountOut) external pure returns (uint128) {
        return UniPoolPairFees.getAmountIn(info.curve, info.isToken0Out, amountOut, info.fees);
    }

    function _curveQuoteIn(bool isToken0, uint256 amountOut) internal view returns (bool ok_, uint256 amountIn_) {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(_collat(isToken0)));
        try this.curveAloneIn(info, uint128(amountOut)) returns (uint128 amountIn) {
            (ok_, amountIn_) = (true, amountIn);
        } catch { }
    }

    function _quoteOut(bool isToken0, uint256 amountIn) internal view returns (bool ok_, uint256 amountOut_) {
        if (amountIn > type(uint128).max) return (false, 0);
        try _p().quoteAmountOut(isToken0, uint128(amountIn)) returns (uint128 amountOut, uint256, uint256, uint256) {
            (ok_, amountOut_) = (true, amountOut);
        } catch { }
    }

    function _borrow(address who, bool isToken0, uint256 amount, int24 tick) internal returns (Opened memory o_) {
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        MockERC20Flex c = _collat(isToken0);
        uint256 before = c.balanceOf(who);
        vm.startPrank(who);
        try pair.borrow(bp) returns (LoanId id, uint128 collateral, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            (o_.ok, o_.id, o_.collateral) = (true, id, collateral);
        } catch (bytes memory reason) {
            o_.ret = reason;
            o_.err = bytes4(reason);
        }
        vm.stopPrank();
        o_.paid = before - c.balanceOf(who);
    }

    function _probe(address who, bool isToken0, uint256 amount, int24 tick) internal returns (Opened memory o_) {
        uint256 snap = vm.snapshotState();
        o_ = _borrow(who, isToken0, amount, tick);
        vm.revertToState(snap);
    }

    function _batch(bool isToken0, LoanParams[] memory loans, address loanOwner, address to)
        internal
        pure
        returns (BorrowMultipleParams memory params_)
    {
        params_ = BorrowMultipleParams({
            isToken0: isToken0, loanParams: loans, owner: loanOwner, to: to, callbackData: ""
        });
    }

    function _repay(address who, LoanId id, uint256 amount, bool requireCash) internal returns (bool ok_, bytes4 err_) {
        RepayParams memory rp = RepayParams({
            loanId: id,
            amount: uint128(amount),
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: requireCash,
            callbackData: ""
        });
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.repay(rp, batch) returns (bool success, uint256, bytes memory batchAfter) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batchAfter);
            ok_ = success;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _move(address who, LoanId id, int24 tick)
        internal
        returns (bool ok_, uint128 collateral_, bytes4 err_, bytes memory ret_)
    {
        MoveLoanTickParams memory mp = MoveLoanTickParams({
            loanId: id, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.moveLoanTick(mp, batch) returns (uint128 collateral, bytes memory batchAfter) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batchAfter);
            (ok_, collateral_) = (true, collateral);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
            ret_ = reason;
        }
        vm.stopPrank();
    }

    function _lendCollateral(address who, LoanId id) internal returns (bool ok_, bytes4 err_) {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.lendCollateral(id, batch) returns (bytes memory batchAfter) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batchAfter);
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _unlendCollateral(address who, LoanId id) internal returns (bool ok_, bytes4 err_) {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.unlendCollateral(id, batch) returns (bytes memory batchAfter) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batchAfter);
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _ladder(address who, bool isToken0, uint256 target, uint256 fromOffset, uint256 maxTicks)
        internal
        returns (uint256 loans_)
    {
        int24 base = _frontier(isToken0);
        uint256 minAmount = _minAmount(isToken0);
        for (uint256 k = fromOffset; k < fromOffset + maxTicks; ++k) {
            uint256 have = _borrowed(isToken0);
            if (have >= target) break;
            int24 tick = base + int24(int256(k));
            uint256 amount = FixedPointMathLib.min(_room(tick, isToken0), target - have);
            if (amount < minAmount) continue;
            Opened memory o = _borrow(who, isToken0, amount, tick);
            if (!o.ok && amount / 3 >= minAmount) o = _borrow(who, isToken0, amount / 3, tick);
            if (o.ok) ++loans_;
        }
    }

    function _setLoanFee(bool isToken0, uint24 pips) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setProtocolLoanFeePips(pips, tokens);
    }

    function _bps(uint256 part, uint256 whole) internal pure returns (uint256 bps_) {
        bps_ = whole == 0 ? 0 : part * 10_000 / whole;
    }

    function _n(uint256 value) internal view returns (string memory text_) {
        text_ = vm.toString(value);
    }

    function _isCostOrDomainRefusal(bytes4 err) internal pure returns (bool cost_) {
        cost_ = err == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector
            || err == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
            || err == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
            || err == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector;
    }

    function _isLimitRefusal(bytes4 err) internal pure returns (bool limit_) {
        limit_ = err == IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector
            || err == IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector
            || err == IUniPoolPairCore.UniPoolPairInvalidTick.selector;
    }

    function _loanCoversItsSwap(bool isToken0, uint256 amount, int24 tick) internal returns (uint8 outcome_) {
        uint256 snap = vm.snapshotState();
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (o.ok) _check("after a loan");
        vm.revertToState(snap);
        if (!o.ok) return o.err == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector ? 2 : 0;
        (bool quoted, uint256 swapIn) = _quoteIn(isToken0, amount);
        if (quoted) assertGe(o.collateral, swapIn, "a loan posts at least what a swap of its amount costs");
        (bool curveQuoted, uint256 curveIn) = _curveQuoteIn(isToken0, amount);
        if (curveQuoted) assertGe(o.collateral, curveIn, "a loan posts at least the curve's price for its amount");
        (bool sold, uint256 out) = _quoteOut(isToken0, o.paid);
        if (sold) assertGe(out, amount, "swapping what the loan cost brings at least what the loan lent");
        outcome_ = 1;
    }

    function _eachLoanPostsAtLeastItsSwap(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        uint256 variant = s.curve % 3;
        if (variant == 1) _walls(4, 2000, isToken0, true);
        if (variant == 2) {
            _otherSwap(uint128(_reserveIn(isToken0) / 25), isToken0);
            _nextBlock(12);
        }
        int24 base = _frontier(isToken0);
        int24[7] memory offsets = [int24(1), 4, 7, 10, 13, _ticksFor(0.25e18), _ticksFor(0.6e18)];
        uint256 minAmount = _minAmount(isToken0);
        uint256 admitted;
        uint256 refused;
        for (uint256 k; k < offsets.length; ++k) {
            int24 tick = base + offsets[k];
            uint256 room = _room(tick, isToken0);
            uint256[3] memory sizes = [room, room / 7, room / 211];
            for (uint256 j; j < 3; ++j) {
                if (sizes[j] < minAmount) continue;
                uint8 outcome = _loanCoversItsSwap(isToken0, sizes[j], tick);
                if (outcome == 1) ++admitted;
                if (outcome == 2) ++refused;
            }
        }
        exercised_ = admitted != 0;
        if (!exercised_) why = "no loan admitted";
        console2.log(
            string.concat("LOANS-CHECKED|", _sideName(s, isToken0), "|admitted, refused on the swap price, variant"),
            admitted,
            refused,
            variant
        );
    }

    function _costFloorRefusesTheCheapestTicks(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        try factory.setFees(140_000, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, _pairList()) { }
        catch {
            why = "fees refused";
            return false;
        }
        int24 base = _frontier(isToken0);
        uint256 amount = type(uint256).max;
        for (uint256 k = 1; k <= 14; ++k) {
            uint256 room = _room(base + int24(int256(k)), isToken0);
            if (room != 0 && room < amount) amount = room;
        }
        if (amount == type(uint256).max || amount < _minAmount(isToken0)) {
            why = "no room at the first ticks";
            return false;
        }
        uint256 refused;
        uint256 admitted;
        uint256 firstAdmitted = type(uint256).max;
        uint256 lastRefused;
        for (uint256 k = 1; k <= 14; ++k) {
            int24 tick = base + int24(int256(k));
            if (_room(tick, isToken0) < amount) continue;
            uint8 outcome = _loanCoversItsSwap(isToken0, amount, tick);
            if (outcome == 1) {
                ++admitted;
                if (firstAdmitted == type(uint256).max) firstAdmitted = k;
            }
            if (outcome == 2) {
                ++refused;
                lastRefused = k;
            }
        }
        console2.log(
            string.concat("FLOOR|", _sideName(s, isToken0)), refused, admitted, _bps(amount, _reserve(isToken0))
        );
        if (refused != 0 && admitted != 0) {
            assertLt(lastRefused, firstAdmitted, "the swap price refuses the cheapest ticks and admits the dearer ones");
        }
        exercised_ = refused != 0;
        if (!exercised_) why = "the swap price never bound";
    }

    function _borrowAgainstItsSwap(bool isToken0, uint256 amount, int24 tick, Series memory run)
        internal
        returns (Opened memory o_)
    {
        (bool quoted, uint256 swapIn) = _quoteIn(isToken0, amount);
        o_ = _borrow(theBorrower, isToken0, amount, tick);
        if (!o_.ok || !quoted) return o_;
        assertGe(o_.collateral, swapIn, "each loan of a series posts at least what a swap of its amount costs");
        ++run.compared;
    }

    function _splitRun(bool isToken0, uint256 maxLoans) internal returns (Series memory run_) {
        int24 base = _frontier(isToken0);
        uint256 minAmount = _minAmount(isToken0);
        run_.borrowed = new uint256[](maxLoans);
        run_.paid = new uint256[](maxLoans);
        for (uint256 k = 1; k <= 3 * maxLoans && run_.n < maxLoans; ++k) {
            int24 tick = base + int24(int256(k));
            uint256 room = _room(tick, isToken0);
            if (room < minAmount) continue;
            Opened memory o = _borrowAgainstItsSwap(isToken0, room, tick, run_);
            if (!o.ok && room / 2 >= minAmount) {
                room /= 2;
                o = _borrowAgainstItsSwap(isToken0, room, tick, run_);
            }
            if (!o.ok) continue;
            run_.borrowed[run_.n] = (run_.n == 0 ? 0 : run_.borrowed[run_.n - 1]) + room;
            run_.paid[run_.n] = (run_.n == 0 ? 0 : run_.paid[run_.n - 1]) + o.paid;
            ++run_.n;
        }
    }

    function _splitAgainstOneSwap(bool isToken0, uint256 maxLoans) internal returns (Split memory r_) {
        r_.reserve = _reserve(isToken0);
        uint256 snap = vm.snapshotState();
        Series memory run = _splitRun(isToken0, maxLoans);
        if (run.n != 0) _check("after the split loans");
        vm.revertToState(snap);
        (r_.loans, r_.compared) = (run.n, run.compared);
        if (run.n == 0) return r_;
        (r_.borrowed, r_.paid) = (run.borrowed[run.n - 1], run.paid[run.n - 1]);
        for (uint256 i; i < run.n; ++i) {
            (bool sold, uint256 out) = _quoteOut(isToken0, run.paid[i]);
            if (!sold) {
                ++r_.unquotable;
                continue;
            }
            if (i == run.n - 1) r_.swapOut = out;
            if (out < run.borrowed[i]) {
                uint256 bps = (run.borrowed[i] - out) * 10_000 / (out == 0 ? 1 : out);
                if (bps >= r_.worstBps) (r_.worstBps, r_.worstAt) = (bps, i + 1);
            }
        }
    }

    function _seriesOnEverySide(function(Shape memory, bool) internal returns (bool, Split memory) setting)
        internal
        returns (SeriesTally memory t_)
    {
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                (bool measured, Split memory r) = setting(_loopShape(i), d == 0);
                vm.revertToState(root);
                if (measured) ++t_.sides;
                t_.loansCompared += r.compared;
                if (r.worstBps != 0) ++t_.sidesWithAnAdvantage;
                if (r.worstBps > t_.worst) t_.worst = r.worstBps;
            }
        }
        console2.log("SERIES|sides measured, loans compared with their own swap", t_.sides, t_.loansCompared);
        console2.log(
            "SERIES|sides where the series brings more than one swap, worst in bps", t_.sidesWithAnAdvantage, t_.worst
        );
    }

    function _logSplit(string memory tag, Shape memory s, bool isToken0, Split memory r) internal view {
        console2.log(
            string.concat(
                "SPLIT|",
                tag,
                "|",
                _sideName(s, isToken0),
                "|loans ",
                _n(r.loans),
                "|borrowed ",
                _n(r.borrowed),
                "|bps of reserve ",
                _n(_bps(r.borrowed, r.reserve)),
                "|paid ",
                _n(r.paid),
                "|swap of what was paid brings ",
                _n(r.swapOut),
                "|worst advantage bps ",
                _n(r.worstBps),
                "|after loans ",
                _n(r.worstAt),
                "|unquotable ",
                _n(r.unquotable)
            )
        );
    }

    function _splitAtDefaultCaps(Shape memory s, bool isToken0) internal returns (bool exercised_, Split memory r_) {
        _open(s, false, false);
        r_ = _splitAgainstOneSwap(isToken0, 60);
        _logSplit("default caps", s, isToken0, r_);
        exercised_ = r_.loans >= 2;
        if (!exercised_) why = "fewer than two loans";
    }

    function _splitWithLends(Shape memory s, bool isToken0) internal returns (bool exercised_, Split memory r_) {
        _open(s, false, false);
        uint128 budget = _p().getMaxLendAssets(isToken0);
        if (budget < _minAmount(isToken0)) {
            why = "no lend budget";
            return (false, r_);
        }
        vm.prank(theLender);
        try pair.lendAssets(isToken0, budget, address(0)) { }
        catch {
            why = "lend refused";
            return (false, r_);
        }
        r_ = _splitAgainstOneSwap(isToken0, 60);
        _logSplit("default caps and a full lend budget", s, isToken0, r_);
        exercised_ = r_.loans >= 2;
        if (!exercised_) why = "fewer than two loans";
    }

    function _splitAtRaisedCaps(Shape memory s, bool isToken0) internal returns (bool exercised_, Split memory r_) {
        _open(s, true, false);
        r_ = _splitAgainstOneSwap(isToken0, 40);
        _logSplit("largest limits the factory allows", s, isToken0, r_);
        exercised_ = r_.loans >= 2;
        if (!exercised_) why = "fewer than two loans";
    }

    function _assertOnePastTheBorrowableIsRefused(bool isToken0, int24 tick) internal {
        uint256 past = FixedPointMathLib.max(_headroom(isToken0) + 1, _minAmount(isToken0));
        Opened memory over = _probe(bob, isToken0, past, tick);
        assertFalse(over.ok, "more than what is left of the borrowable is refused");
        assertEq(
            over.err, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector, "the refusal names the global limit"
        );
    }

    function _borrowTowardTheLimit(Shape memory s, bool isToken0, uint256 room, int24 tick)
        internal
        returns (bool ok_)
    {
        Opened memory o = _borrow(theBorrower, isToken0, room, tick);
        if (!o.ok) {
            if (!_isCostOrDomainRefusal(o.err)) {
                console2.log(string.concat("OTHER-REFUSAL|", _sideName(s, isToken0), "|", vm.toString(o.ret)));
            }
            assertFalse(_isLimitRefusal(o.err), "what the pool says is borrowable passes its limits");
            uint256 part = _reserve(isToken0) / 8;
            if (part >= room || part < _minAmount(isToken0)) return false;
            o = _borrow(theBorrower, isToken0, part, tick);
            if (!o.ok) {
                assertFalse(_isLimitRefusal(o.err), "a part of what is borrowable passes the limits too");
                return false;
            }
        }
        ok_ = true;
    }

    function _neverAboveBorrowable(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 base = _frontier(isToken0);
        uint256 minAmount = _minAmount(isToken0);
        _assertOnePastTheBorrowableIsRefused(isToken0, base + 3);
        uint256 loans;
        uint256 probes;
        for (uint256 k = 1; k <= 160; ++k) {
            if (_headroom(isToken0) < minAmount) break;
            int24 tick = base + int24(int256(k));
            uint256 room = _room(tick, isToken0);
            if (room < minAmount) continue;
            if (probes < 3) {
                Opened memory over = _probe(theBorrower, isToken0, room + 1, tick);
                assertFalse(over.ok, "one unit past what the pool says is borrowable is refused");
                ++probes;
            }
            if (!_borrowTowardTheLimit(s, isToken0, room, tick)) continue;
            ++loans;
            assertLe(_debt(isToken0), _cap(isToken0), "borrowed stays within borrowable after every loan");
            _check("after a loan toward the limit");
        }
        _assertOnePastTheBorrowableIsRefused(isToken0, base + 3);
        bool reached = _headroom(isToken0) < minAmount;
        if (reached) {
            Opened memory late = _probe(bob, isToken0, minAmount, base + 200);
            assertFalse(late.ok, "nothing more can be borrowed once the borrowable is used up");
            assertEq(
                late.err,
                IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector,
                "the refusal names the global limit"
            );
        }
        console2.log(
            string.concat(reached ? "CAP-REACHED|" : "CAP-NOT-REACHED|", _sideName(s, isToken0)),
            loans,
            _bps(_debt(isToken0), _cap(isToken0))
        );
        exercised_ = loans != 0;
        if (!exercised_) why = "no loan admitted";
        if (!exercised_ && _cap(isToken0) < minAmount) {
            exercised_ = true;
            why = "nothing is borrowable at this setting: the smallest loan is refused";
        }
    }

    function _tickBufferKeepsALoanAway(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        if (s.curve % 2 == 1) _otherSwap(uint128(_reserveIn(isToken0) / 30), isToken0);
        int24 lendTick = _lendTick(isToken0);
        int24 buffer = _p().getTickBuffer();
        int24 frontier = lendTick + buffer;
        assertGe(buffer, 0, "the gap between the price and a new loan is never negative");
        if (knobs.groups == 0) assertGt(buffer, 0, "the test configuration keeps a gap");
        int24[4] memory inside =
            [lendTick, lendTick + (buffer > 0 ? int24(1) : int24(0)), frontier - buffer / 2, frontier];
        uint256 amount = _smallAmount(isToken0);
        for (uint256 i; i < inside.length; ++i) {
            assertEq(_room(inside[i], isToken0), 0, "nothing is borrowable inside the gap");
            Opened memory refused = _probe(theBorrower, isToken0, amount, inside[i]);
            assertFalse(refused.ok, "a loan inside the gap is refused");
            assertEq(refused.err, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "the refusal names the tick");
        }
        (,, int24 maxTick,) = _p().getTickGrid();
        if (frontier + 1 >= maxTick) {
            assertEq(_room(maxTick - 1, isToken0), 0, "a gap wider than the grid leaves nothing to borrow");
            Opened memory nowhere = _probe(theBorrower, isToken0, amount, maxTick - 1);
            assertFalse(nowhere.ok, "a gap wider than the grid refuses every loan");
            assertEq(nowhere.err, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "the refusal names the tick");
            why = "gap wider than the grid: no loan anywhere";
            return true;
        }
        amount = FixedPointMathLib.min(amount, _room(frontier + 1, isToken0));
        if (amount < _minAmount(isToken0)) {
            why = "no room right past the gap";
            return false;
        }
        _collat(isToken0).mint(theBorrower, type(uint128).max);
        Opened memory o = _borrow(theBorrower, isToken0, amount, frontier + 1);
        if (!o.ok) {
            why = "first tick past the gap refused on cost";
            (uint256 onTick, uint256 inRange) = _rooms(frontier + 1, isToken0);
            console2.log(
                string.concat(
                    "GAP-EDGE-REFUSED|",
                    _sideName(s, isToken0),
                    "|buffer ",
                    vm.toString(int256(buffer)),
                    "|frontier ",
                    vm.toString(int256(frontier)),
                    "|max tick ",
                    vm.toString(int256(maxTick)),
                    "|amount, room on the tick, in the group ",
                    _n(amount),
                    " ",
                    _n(onTick),
                    " ",
                    _n(inRange),
                    "|refusal ",
                    vm.toString(o.ret)
                )
            );
            assertTrue(_isCostOrDomainRefusal(o.err), "the first tick past the gap is open");
            return false;
        }
        assertEq(_loan(o.id).tick, frontier + 1, "the loan sits on the tick it asked for");
        _check("after the loan at the gap's edge");
        exercised_ = true;
    }

    function _collateralFollowsTheTickPrice(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 near = _frontier(isToken0) + 2;
        int24 far = near + _ticksFor(0.03e18);
        uint256 amount = FixedPointMathLib.min(
            7 * _smallAmount(isToken0) + 1, FixedPointMathLib.min(_room(near, isToken0), _room(far, isToken0)) / 2
        );
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        Opened memory o1 = _probe(theBorrower, isToken0, amount, near);
        Opened memory o2 = _probe(theBorrower, isToken0, amount, far);
        Opened memory twice = _probe(theBorrower, isToken0, 2 * amount, near);
        if (!o1.ok || !o2.ok) {
            why = "loan refused";
            return false;
        }
        uint256 p1 = _tickPrice(near, isToken0, true);
        uint256 p2 = _tickPrice(far, isToken0, true);
        assertGt(o2.collateral, o1.collateral, "a liquidation price further away asks for more collateral");
        assertApproxEqAbs(
            uint256(o1.collateral) * p2,
            uint256(o2.collateral) * p1,
            p1 + p2,
            "the collateral is proportional to the liquidation price of the tick"
        );
        if (twice.ok) assertApproxEqAbs(twice.collateral, 2 * uint256(o1.collateral), 1, "twice the loan, twice it");
        (bool quoted, uint256 swapIn) = _quoteIn(isToken0, amount);
        console2.log(
            string.concat(
                "COLLATERAL|",
                _sideName(s, isToken0),
                "|borrowed ",
                _n(amount),
                "|at the near tick ",
                _n(o1.collateral),
                "|at the far tick ",
                _n(o2.collateral),
                "|near price ",
                _n(p1),
                "|far price ",
                _n(p2),
                "|a swap of the amount costs ",
                _n(quoted ? swapIn : 0)
            )
        );
        bool moved = _otherSwap(uint128(_reserveIn(!isToken0) / 40), !isToken0);
        if (moved) {
            Opened memory o3 = _probe(theBorrower, isToken0, amount, near);
            if (o3.ok) assertEq(o3.collateral, o1.collateral, "the collateral does not follow the market price");
        }
        exercised_ = true;
    }

    function _assertRefusedByTheLimitThatBinds(Opened memory refused, bool isToken0, uint256 amount, string memory what)
        internal
    {
        assertFalse(refused.ok, what);
        assertEq(
            refused.err,
            _headroom(isToken0) < amount
                ? IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector
                : IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector,
            "the limit that binds refuses"
        );
    }

    function _fillTheGroup(bool isToken0, int24 from, int24 to) internal {
        uint256 minAmount = _minAmount(isToken0);
        for (int24 t = from; t < to; ++t) {
            uint256 room = _room(t, isToken0);
            if (room >= minAmount) _borrow(carol, isToken0, room, t);
        }
    }

    function _assertAFullGroupTakesNoMore(bool isToken0, int24 first, int24 next, uint256 beyondBefore, uint256 dust)
        internal
    {
        uint256 minAmount = _minAmount(isToken0);
        for (int24 t = first; t < next; ++t) {
            _assertRefusedByTheLimitThatBinds(
                _probe(bob, isToken0, dust, t), isToken0, dust, "a full group takes no more on any of its ticks"
            );
        }
        uint256 beyond = _room(next, isToken0);
        console2.log(
            "NEXT-GROUP|room of the next group before the fill, borrowable left, room now",
            beyondBefore,
            _headroom(isToken0),
            beyond
        );
        assertEq(
            beyond,
            FixedPointMathLib.min(beyondBefore, _headroom(isToken0)),
            "a full group leaves the next group's limits as they were"
        );
        if (beyondBefore == 0) {
            Opened memory none = _probe(bob, isToken0, minAmount, next);
            assertFalse(none.ok, "a group that reads no room takes no loan");
            assertTrue(_isLimitRefusal(none.err), "a group that reads no room refuses by its limits");
        } else if (knobs.groups == 0) {
            assertGt(beyond, 0, "the next group still has room");
        }
        if (beyond >= minAmount) {
            Opened memory further = _borrow(bob, isToken0, beyond, next);
            assertTrue(further.ok || _isCostOrDomainRefusal(further.err), "the next group lends");
        }
    }

    function _tickAndGroupLimits(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, false, false);
        (, int24 first) = UniPoolPairTicks._calcTickRangeBounds(_frontier(isToken0) + 1, grid);
        (, int24 next) = UniPoolPairTicks._calcTickRangeBounds(first, grid);
        uint256 minAmount = _minAmount(isToken0);
        (uint256 onTick, uint256 inRange) = _rooms(first, isToken0);
        {
            (uint32 tickBps, uint32 rangeBps) = _p().getMaxBorrowPerTickAndRange();
            if (tickBps == 0 || rangeBps == 0) {
                assertEq(FixedPointMathLib.min(onTick, inRange), 0, "a limit set to zero leaves nothing to borrow");
                _assertRefusedByTheLimitThatBinds(
                    _probe(bob, isToken0, minAmount, first),
                    isToken0,
                    minAmount,
                    "a limit set to zero refuses every loan"
                );
                why = "a limit set to zero: no loan";
                return true;
            }
        }
        if (onTick < 2 * minAmount || inRange < 2 * minAmount) {
            why = "limits under the minimum loan";
            return false;
        }
        bool tickBound;
        bool groupFull;
        {
            uint256 beyondBefore;
            {
                uint256 x = FixedPointMathLib.min(onTick, inRange);
                if (x + 2 * minAmount > _headroom(isToken0)) {
                    why = "the global limit binds before the tick's";
                    return false;
                }
                beyondBefore = _room(next, isToken0);
                (, uint256 groupElsewhere) = _rooms(first + 1, isToken0);
                _assertRefusedByTheLimitThatBinds(
                    _probe(bob, isToken0, x + 1, first),
                    isToken0,
                    x + 1,
                    "one unit past the tick's or the group's limit is refused"
                );
                {
                    Opened memory o = _borrow(theBorrower, isToken0, x, first);
                    if (!o.ok) {
                        why = "first loan refused";
                        return false;
                    }
                }
                (uint256 onAfter,) = _rooms(first, isToken0);
                {
                    (, uint256 groupElsewhereAfter) = _rooms(first + 1, isToken0);
                    if (first + 1 < next) {
                        assertEq(
                            groupElsewhereAfter,
                            FixedPointMathLib.zeroFloorSub(groupElsewhere, x),
                            "a loan uses up its group's limit for every tick of it"
                        );
                    }
                }
                tickBound = onTick <= inRange;
                if (tickBound) {
                    assertEq(onAfter, 0, "the tick is full");
                    _assertRefusedByTheLimitThatBinds(
                        _probe(bob, isToken0, minAmount, first), isToken0, minAmount, "a full tick takes no more"
                    );
                }
            }
            _fillTheGroup(isToken0, first + 1, next);
            (, uint256 groupLeft) = _rooms(next - 1, isToken0);
            uint256 dust = FixedPointMathLib.max(minAmount, inRange / 1000);
            groupFull = groupLeft < dust / 2;
            if (groupFull) _assertAFullGroupTakesNoMore(isToken0, first, next, beyondBefore, dust);
        }
        _check("after the group filled");
        console2.log(
            string.concat(
                "LIMITS|",
                _sideName(s, isToken0),
                "|tick limit bps of reserve ",
                _n(_bps(onTick, _reserve(isToken0))),
                "|group limit bps of reserve ",
                _n(_bps(inRange, _reserve(isToken0))),
                "|ticks in the group ",
                _n(uint256(int256(next - first))),
                tickBound ? "|tick bound" : "|group bound",
                groupFull ? "|group filled" : "|group not filled"
            )
        );
        exercised_ = tickBound || groupFull;
        if (!exercised_) why = "neither limit bound";
    }

    function _bandBracketsThePrice(Shape memory s, bool startUp) internal returns (bool exercised_) {
        _open(s, true, true);
        uint256 outside;
        uint256 landed;
        for (uint256 i; i < 6; ++i) {
            bool dir = (i % 2 == 0) == startUp;
            if (i == 3) _applyKnobs(lateKnobs);
            if (_pushOnce(_reserveIn(dir) / (20 + 7 * i), dir)) ++landed;
            (uint256 buy, uint256 sell) = _p().getPriceBand();
            uint256 spot = pair.spotWad();
            if (spot > buy || spot < sell) ++outside;
            _nextBlock(1 + 17 * i);
            pair.updateState();
            (buy, sell) = _p().getPriceBand();
            spot = pair.spotWad();
            assertGe(buy, spot, "the buy price is at or above the spot once the block is opened");
            assertLe(sell, spot, "the sell price is at or below the spot once the block is opened");
        }
        console2.log(
            string.concat("BAND|", _shapeName(s), "|reads outside the stored band in the swap's block, swaps landed"),
            outside,
            landed
        );
        exercised_ = landed != 0;
        if (!exercised_) why = "no swap landed";
    }

    function _inBlockStart(Shape memory s) internal returns (InBlock memory b_) {
        _open(s, true, true);
        _nextBlock(uint256(_p().getPriceDecay()) + 1);
        pair.updateState();
        (b_.buy0, b_.sell0) = _p().getPriceBand();
        b_.spot0 = pair.spotWad();
        assertGe(b_.buy0, b_.spot0, "at the block's start the buy price is at or above the pool price");
        assertLe(b_.sell0, b_.spot0, "at the block's start the sell price is at or below the pool price");
    }

    function _pushInTheBlock(InBlock memory b, bool up) internal returns (bool crossed_) {
        uint256 size = _reserveIn(!up) / 30;
        for (uint256 j; j < 6 && !crossed_; ++j) {
            if (_otherSwap(uint128(size), !up)) {
                b.pushedIn += size;
                crossed_ = up ? pair.spotWad() > b.buy0 : pair.spotWadUp() < b.sell0;
            } else {
                size /= 4;
            }
        }
        (b.spot1, b.spot1Up) = (pair.spotWad(), pair.spotWadUp());
    }

    function _flowOf(bool isToken0Out, uint256 amountIn) internal returns (Flow memory f_) {
        uint256 snap = vm.snapshotState();
        (Run memory r, Vm.Log[] memory logs) = _swapRunLogged(isToken0Out, uint128(amountIn), 0, false, 0);
        if (r.ok) {
            _check("after the swap that follows the push");
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
                if (logs[i].topics[0] != IUniPoolPairCore.Swap.selector) continue;
                SwapFlowData memory flow = abi.decode(logs[i].data, (SwapFlowData));
                (f_.ok, f_.netIn, f_.out) = (flow.residualOut != 0, flow.residualNetIn, flow.residualOut);
            }
        }
        vm.revertToState(snap);
    }

    function _assertTheNextBuyerAndSeller(InBlock memory b) internal returns (Flow memory buyer_, Flow memory seller_) {
        buyer_ = _flowOf(false, _reserveIn(false) / 5000);
        seller_ = _flowOf(true, _reserveIn(true) / 5000);
        (uint256 unit0, uint256 unit1) = (_unit(true), _unit(false));
        if (buyer_.ok) {
            assertGe(
                buyer_.netIn * unit1 * 1e18,
                FixedPointMathLib.max(b.buy0, b.spot1) * buyer_.out * unit0,
                "the next buyer pays at least the higher of the block's buy price and the pool price"
            );
        }
        if (seller_.ok) {
            assertLe(
                seller_.out * unit1 * 1e18,
                FixedPointMathLib.min(b.sell0, b.spot1Up) * seller_.netIn * unit0,
                "the next seller gets at most the lower of the block's sell price and the pool price"
            );
        }
    }

    function _frontierInTheBlock(InBlock memory b, bool isToken0) internal view returns (Frontier memory f_) {
        int24 buffer = _p().getTickBuffer();
        uint256 m = _multiplier(isToken0);
        uint256 bandOnly = isToken0 ? FixedPointMathLib.fullMulDivUp(1e18, 1e18, b.sell0) : b.buy0;
        f_.lendingPrice = isToken0
            ? FixedPointMathLib.fullMulDivUp(1e18, 1e18, FixedPointMathLib.min(b.sell0, b.spot1))
            : FixedPointMathLib.max(b.buy0, b.spot1Up);
        f_.live = _p().calcTickAtPrice(f_.lendingPrice, m, RAY, true) + buffer;
        f_.bandOnly = _p().calcTickAtPrice(bandOnly, m, RAY, true) + buffer;
    }

    function _assertTheLendingPrice(InBlock memory b, bool isToken0, bool up) internal returns (Frontier memory f_) {
        f_ = _frontierInTheBlock(b, isToken0);
        if (up != isToken0) assertGe(f_.live, f_.bandOnly, "the pool price past the band pushes a new loan further");
        else assertEq(f_.live, f_.bandOnly, "on the other side the band's price stays the lending price");
        int24 strict = f_.live - _p().getTickBuffer();
        assertGe(
            _p().calcPriceAtTick(strict, _multiplier(isToken0), RAY, true),
            f_.lendingPrice,
            "the lending price sits at or under the price of its tick"
        );
        assertLt(
            _p().calcPriceAtTick(strict - 1, _multiplier(isToken0), RAY, false),
            f_.lendingPrice,
            "and above the price of the tick under it"
        );
        uint256 amount = _smallAmount(isToken0);
        f_.closedByThePoolPrice = uint256(int256(f_.live - f_.bandOnly));
        for (int24 t = f_.bandOnly + 1; t <= f_.live && t <= f_.bandOnly + 40; ++t) {
            assertEq(_room(t, isToken0), 0, "a tick the block's band alone would open reads no room");
            if (t > f_.bandOnly + 3) continue;
            Opened memory refused = _probe(theBorrower, isToken0, amount, t);
            assertFalse(refused.ok, "a tick the block's band alone would open is refused");
            assertEq(refused.err, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "the refusal names the tick");
        }
        assertEq(_room(f_.live, isToken0), 0, "nothing is borrowable at the lending price plus the gap");
        amount = FixedPointMathLib.min(amount, _room(f_.live + 1, isToken0));
        if (amount < _minAmount(isToken0)) return f_;
        Opened memory o = _probe(theBorrower, isToken0, amount, f_.live + 1);
        assertTrue(o.ok || _isCostOrDomainRefusal(o.err), "the first tick past the lending price and the gap is open");
    }

    function _usedPricesBracketThePoolPrice(Shape memory s, bool up) internal returns (bool exercised_) {
        InBlock memory b = _inBlockStart(s);
        if (!_pushInTheBlock(b, up)) {
            why = "the push did not leave the block's band";
            return false;
        }
        {
            (uint256 buy, uint256 sell) = _p().getPriceBand();
            assertEq(buy, b.buy0, "in the block the view keeps the buy price of the block's start");
            assertEq(sell, b.sell0, "in the block the view keeps the sell price of the block's start");
        }
        (Flow memory buyer, Flow memory seller) = _assertTheNextBuyerAndSeller(b);
        Frontier memory f0 = _assertTheLendingPrice(b, true, up);
        Frontier memory f1 = _assertTheLendingPrice(b, false, up);
        _check("after the push");
        _nextBlock(1);
        pair.updateState();
        {
            (uint256 buy, uint256 sell) = _p().getPriceBand();
            uint256 spot = pair.spotWad();
            assertGe(buy, spot, "at the next block the view's buy price is at or above the pool price again");
            assertLe(sell, spot, "at the next block the view's sell price is at or below the pool price again");
            if (up) assertGt(buy, b.buy0, "at the next block the view's buy price has followed the push");
            else assertLt(sell, b.sell0, "at the next block the view's sell price has followed the push");
        }
        _logInBlock(s, up, b, [buyer, seller], [f0, f1]);
        (lastInBlock, lastBuyer, lastSeller, lastFrontier0, lastFrontier1) = (b, buyer, seller, f0, f1);
        exercised_ = buyer.ok && seller.ok;
        if (!exercised_) why = "a swap after the push did not land";
    }

    function _netPrice(Flow memory f, bool buyer) internal view returns (uint256 price_) {
        if (!f.ok) return 0;
        (uint256 unit0, uint256 unit1) = (_unit(true), _unit(false));
        price_ = buyer ? f.netIn * unit1 * 1e18 / (f.out * unit0) : f.out * unit1 * 1e18 / (f.netIn * unit0);
    }

    function _logInBlock(Shape memory s, bool up, InBlock memory b, Flow[2] memory flows, Frontier[2] memory f)
        internal
        view
    {
        string memory line = string.concat(
            "IN-BLOCK|", _shapeName(s), up ? "|pushed up" : "|pushed down", "|band at the start, buy and sell "
        );
        line = _two(line, b.buy0, b.sell0);
        line = _two(string.concat(line, "|pool price before and after the push "), b.spot0, b.spot1);
        line = _two(
            string.concat(line, "|net price of the next buyer, of the next seller "),
            _netPrice(flows[0], true),
            _netPrice(flows[1], false)
        );
        line = string.concat(
            line,
            "|first tick a token0 loan may take, band alone ",
            vm.toString(int256(f[0].live + 1)),
            " ",
            vm.toString(int256(f[0].bandOnly + 1))
        );
        console2.log(
            string.concat(
                line,
                "|token1 loan ",
                vm.toString(int256(f[1].live + 1)),
                " ",
                vm.toString(int256(f[1].bandOnly + 1)),
                "|ticks closed by the pool price ",
                _n(f[0].closedByThePoolPrice + f[1].closedByThePoolPrice)
            )
        );
    }

    function _pushOnce(uint256 size, bool dir) internal returns (bool landed_) {
        for (uint256 j; j < 4 && !landed_; ++j) {
            landed_ = _otherSwap(uint128(size), dir);
            size /= 8;
        }
    }

    function _pushSpotPast(bool isToken0, int24 tick) internal returns (uint256 pushes_, uint256 waits_) {
        uint256 decay = _p().getPriceDecay();
        uint256 top = _reserveIn(isToken0) / 12;
        uint256 budget = 16 * top;
        uint256 size = top;
        uint256 landedAt;
        for (uint256 i; i < 400 && size <= budget && _spotTickOnLoanAxis(isToken0) < tick; ++i) {
            if (_otherSwap(uint128(size), isToken0)) {
                budget -= size;
                landedAt = size;
                ++pushes_;
                continue;
            }
            if (size / 2 > top / 4096 && (landedAt == 0 || size > landedAt / 4)) {
                size /= 2;
                continue;
            }
            _nextBlock(decay < 12 ? 12 : decay);
            pair.updateState();
            ++waits_;
            (size, landedAt) = (top, 0);
        }
    }

    function _spotTickOnLoanAxis(bool isToken0) internal view returns (int24 tick_) {
        uint256 price = isToken0 ? FixedPointMathLib.fullMulDiv(1e18, 1e18, pair.spotWadUp()) : pair.spotWad();
        tick_ = _p().calcTickAtPrice(price, _multiplier(isToken0), RAY, false);
    }

    function _slowTickOnLoanAxis(bool isToken0) internal view returns (int24 tick_) {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 price = isToken0 ? FixedPointMathLib.fullMulDiv(1e18, 1e18, buy) : sell;
        tick_ = _p().calcTickAtPrice(price, _multiplier(isToken0), RAY, false);
    }

    function _liquidationWaitsForTheSlowPrice(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 2;
        uint256 amount = FixedPointMathLib.min(_smallAmount(isToken0), _room(tick, isToken0));
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        _nextBlock(12);
        pair.updateState();
        (uint256 pushes, uint256 waits) = _pushSpotPast(isToken0, tick);
        if (_spotTickOnLoanAxis(isToken0) < tick) {
            why = "the spot could not be pushed past the liquidation price";
            return false;
        }
        if (_slowTickOnLoanAxis(isToken0) >= tick) {
            assertGt(waits, 0, "within one block the slow price cannot reach the liquidation price with the spot");
            why = "the slow price reached the liquidation price together with the spot";
            return false;
        }
        assertTrue(_active(o.id), "the loan is still open while the slow price has not reached it");
        pair.liquidate();
        assertTrue(_active(o.id), "a loan is not liquidated the moment the spot crosses its liquidation price");
        _check("after the push");
        _nextBlock(uint256(_p().getPriceDecay()) + 1);
        pair.liquidate();
        assertFalse(_active(o.id), "the loan is liquidated once the slow price reaches its liquidation price");
        _check("after the liquidation");
        console2.log(
            string.concat(
                "SLOW-PRICE|",
                _sideName(s, isToken0),
                "|tolerance bps ",
                _n(_p().getSwapPriceToleranceBps()),
                "|band seconds ",
                _n(_p().getPriceDecay()),
                "|pushes, blocks waited"
            ),
            pushes,
            waits
        );
        exercised_ = true;
    }

    function _rate(bool isToken0) internal view returns (uint256 rate_) {
        rate_ = isToken0 ? _p().calcVariableInterestRate0() : _p().calcVariableInterestRate1();
    }

    function _assertInterestIsPaidInTheBorrowedToken(
        Opened memory o,
        bool isToken0,
        uint256 amount,
        uint256 p0,
        uint256 rate
    ) internal {
        uint256 snap = vm.snapshotState();
        LoanInfo memory loan = _loan(o.id);
        uint256 p1 = _tickPrice(loan.tick, isToken0, false);
        uint256 debtBefore = _debtToken(isToken0).balanceOf(theBorrower);
        uint256 collateralBefore = _collat(isToken0).balanceOf(theBorrower);
        (bool repaid,) = _repay(theBorrower, o.id, loan.amount, false);
        if (repaid) {
            uint256 paid = debtBefore - _debtToken(isToken0).balanceOf(theBorrower);
            assertGe(paid, amount, "the debt is repaid in the borrowed token, interest included");
            if (rate == 0) {
                assertLe(paid, amount + 2, "with the interest rate at zero nothing but rounding is added to the debt");
                assertEq(p1, p0, "with the interest rate at zero the liquidation price stays where it is");
            }
            assertEq(
                _collat(isToken0).balanceOf(theBorrower) - collateralBefore,
                o.collateral,
                "no interest is taken from the collateral"
            );
            assertApproxEqAbs(
                p1 * paid,
                p0 * amount,
                2 * (p0 + p1) + p0 * amount / 1e9,
                "the liquidation price of the tick falls exactly as the debt grows"
            );
            _check("after the repay one hour in");
        }
        vm.revertToState(snap);
    }

    function _rateChangeAppliesFromTheNextSecond(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 3 + _ticksFor(0.12e18);
        uint256 amount = FixedPointMathLib.min(5 * _smallAmount(isToken0), _room(tick, isToken0));
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        _ladder(carol, isToken0, _cap(isToken0) * 6 / 10, 10, 60);
        uint256 p0 = _tickPrice(tick, isToken0, false);
        _nextBlock(1 days);
        pair.updateState();
        uint256 pA = _tickPrice(tick, isToken0, false);
        uint256 rateOld = _rate(isToken0);
        _applyKnobs(lateKnobs);
        uint256 rateNew = _rate(isToken0);
        assertEq(_tickPrice(tick, isToken0, false), pA, "a new rate curve changes nothing of what already ran");
        assertEq(_loan(o.id).collateral, o.collateral, "a new rate curve leaves the open loan's collateral alone");
        _nextBlock(1 days);
        pair.updateState();
        uint256 pB = _tickPrice(tick, isToken0, false);
        assertLe(pB, pA, "the liquidation price of the tick never rises with time");
        if (rateNew == 0) assertEq(pB, pA, "from the change on, an interest rate at zero stops the liquidation price");
        if (rateNew >= 2 * rateOld && rateNew >= 1e25) {
            assertGt(pA - pB, p0 - pA, "from the change on, a higher rate brings the liquidation price closer faster");
        }
        if (rateOld >= 2 * rateNew && rateOld >= 1e25) {
            assertLt(pA - pB, p0 - pA, "from the change on, a lower rate brings the liquidation price closer slower");
        }
        console2.log(
            string.concat(
                "RATE-CHANGE|",
                _sideName(s, isToken0),
                "|yearly rate before in 1e-9 ",
                _n(rateOld / 1e18),
                "|after ",
                _n(rateNew / 1e18),
                "|price drop of the day before in 1e-9 ",
                _n((p0 - pA) * 1e9 / p0),
                "|of the day after ",
                _n((pA - pB) * 1e9 / p0)
            )
        );
        _check("after the rate change");
        exercised_ = true;
    }

    function _interestMustCrossATick(bool isToken0, int24 tick, uint256 p0, uint256 rate)
        internal
        view
        returns (bool must_)
    {
        if (rate >= 5e25) return true;
        if (knobs.groups & K_INTEREST == 0 && _debt(isToken0) * 10 >= _cap(isToken0)) return true;
        uint256 price = _tickPrice(tick, isToken0, true);
        must_ = FixedPointMathLib.fullMulDiv(price, price, p0) < _tickPrice(tick - 1, isToken0, false);
    }

    function _logInterest(Shape memory s, bool isToken0, int24 tick, uint256[5] memory m) internal view {
        uint256 price = _tickPrice(tick, isToken0, false);
        console2.log(
            string.concat(
                "INTEREST|",
                _sideName(s, isToken0),
                "|yearly rate in 1e-9 ",
                _n(m[1] / 1e18),
                "|borrowed in 1e-9 of the borrowable ",
                _n(_cap(isToken0) == 0 ? 0 : _debt(isToken0) * 1e9 / _cap(isToken0)),
                "|fall of the tick's liquidation price in 1e-9 ",
                _n((m[0] - price) * 1e9 / m[0]),
                "|one tick in 1e-9 ",
                _n((price - _tickPrice(tick - 1, isToken0, false)) * 1e9 / price),
                "|waits of a week or of 1% of interest, ticks before, ticks after"
            ),
            m[2],
            m[3],
            m[4]
        );
    }

    function _interestBringsTheLiquidationCloser(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        // the fixture's last swap still holds the band off the spot: let it settle, so only interest moves the gap
        _nextBlock(uint256(_p().getPriceDecay()) + 1);
        pair.updateState();
        int24 tick = _frontier(isToken0) + 3;
        uint256 amount = FixedPointMathLib.min(5 * _smallAmount(isToken0), _room(tick, isToken0));
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        _ladder(carol, isToken0, _cap(isToken0) * 6 / 10, 10, 60);
        int24 gap0 = tick - _lendTick(isToken0);
        uint256 p0 = _tickPrice(tick, isToken0, false);
        uint256 rate = _rate(isToken0);
        _nextBlock(1 hours);
        pair.updateState();
        if (_active(o.id)) _assertInterestIsPaidInTheBorrowedToken(o, isToken0, amount, p0, rate);
        if (rate == 0) {
            _nextBlock(4 weeks);
            pair.updateState();
            assertEq(
                _tickPrice(tick, isToken0, false), p0, "with the interest rate at zero time moves no liquidation price"
            );
            why = "interest rate at zero: nothing moves";
            return true;
        }
        int24 gap = tick - _lendTick(isToken0);
        uint256 weeksWaited;
        while (weeksWaited < 90 && gap >= gap0) {
            _nextBlock(FixedPointMathLib.min(7 days, 365 days * 1e25 / rate));
            gap = tick - _lendTick(isToken0);
            ++weeksWaited;
        }
        assertLe(_tickPrice(tick, isToken0, false), p0, "the liquidation price of the tick never rises with time");
        if (rate >= 1e18) {
            assertLt(_tickPrice(tick, isToken0, false), p0, "the liquidation price of the tick falls with the interest");
        }
        _logInterest(
            s, isToken0, tick, [p0, rate, weeksWaited, uint256(int256(gap0)), gap > 0 ? uint256(int256(gap)) : 0]
        );
        if (_interestMustCrossATick(isToken0, tick, p0, rate)) {
            assertLt(gap, gap0, "with time and no trade the liquidation price gets closer to the market");
        }
        if (gap >= gap0) {
            why = "interest too small to cross a tick in ninety weeks";
            return true;
        }
        if (gap < 0) {
            pair.liquidate();
            assertFalse(_active(o.id), "interest alone brought the loan to its liquidation");
            _check("after the interest liquidation");
            return true;
        }
        if (gap == 0) {
            pair.liquidate();
            _check("with the price on the loan's own tick");
            if (!_active(o.id)) return true;
        }
        LoanInfo memory loan = _loan(o.id);
        assertEq(loan.tick, tick, "the loan keeps its tick");
        assertEq(loan.collateral, o.collateral, "the loan keeps its collateral");
        uint256 debtBefore = _debtToken(isToken0).balanceOf(theBorrower);
        uint256 collateralBefore = _collat(isToken0).balanceOf(theBorrower);
        {
            (bool repaid,) = _repay(theBorrower, o.id, loan.amount, false);
            if (!repaid) {
                why = "repay did not land";
                return false;
            }
        }
        assertGt(
            debtBefore - _debtToken(isToken0).balanceOf(theBorrower), amount, "interest is paid in the borrowed token"
        );
        assertEq(
            _collat(isToken0).balanceOf(theBorrower) - collateralBefore,
            o.collateral,
            "no interest is taken from the collateral"
        );
        _check("after the repay");
        exercised_ = true;
    }

    function _openLentPair(Shape memory s, bool isToken0)
        internal
        returns (bool ok_, Opened memory mine_, Opened memory twin_, int24 tick_)
    {
        _open(s, true, true);
        tick_ = _frontier(isToken0) + 6;
        uint256 amount = FixedPointMathLib.min(50 * _smallAmount(isToken0), _room(tick_, isToken0) / 3);
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return (false, mine_, twin_, tick_);
        }
        mine_ = _borrow(theBorrower, isToken0, amount, tick_);
        twin_ = _borrow(bob, isToken0, amount, tick_);
        if (!mine_.ok || !twin_.ok) {
            why = "loan refused";
            return (false, mine_, twin_, tick_);
        }
        _nextBlock(12);
        uint256 capBefore = _cap(!isToken0);
        (bool lent, bytes4 err) = _lendCollateral(theBorrower, mine_.id);
        if (!lent) {
            why = string.concat("collateral not lent ", vm.toString(err));
            return (false, mine_, twin_, tick_);
        }
        LoanInfo memory loan = _loan(mine_.id);
        assertTrue(loan.isLent, "the borrower lends the collateral after the opening");
        assertGt(loan.collateralShares, 0, "the lent collateral holds shares");
        uint256 lendRatio = _p().getLendBorrowBps();
        assertGe(_cap(!isToken0), capBefore, "a lent collateral never lowers what can be borrowed of its token");
        if (lendRatio == 0) {
            assertEq(_cap(!isToken0), capBefore, "with the lends' ratio at zero a lent collateral adds nothing");
        }
        if (uint256(mine_.collateral) * lendRatio >= 20_000) {
            assertGt(_cap(!isToken0), capBefore, "a lent collateral adds to what can be borrowed of its token");
        }
        assertFalse(_loan(twin_.id).isLent, "a collateral is not lent unless its borrower asks");
        ok_ = true;
    }

    function _earnYield(bool isToken0, uint256 secs) internal returns (bool earned_) {
        _ladder(carol, !isToken0, _cap(!isToken0) * 6 / 10, 8, 60);
        uint256 rate = FixedPointMathLib.max(_rate(true), _rate(false));
        if (rate > 12e25) secs = secs * 12e25 / rate;
        _nextBlock(secs);
        pair.updateState();
        earned_ = _p().previewYieldAccumulator(isToken0) > RAY;
    }

    function _lentCollateralPaysItsYieldAtTheRepay(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        (bool ok, Opened memory mine, Opened memory twin, int24 tick) = _openLentPair(s, isToken0);
        if (!ok) return false;
        uint256 walletCollateral = _collat(isToken0).balanceOf(theBorrower);
        uint256 walletDebt = _debtToken(isToken0).balanceOf(theBorrower);
        if (!_earnYield(isToken0, 30 days)) {
            why = "no yield";
            return false;
        }
        if (!_active(mine.id) || !_active(twin.id)) {
            why = "loan became due";
            return false;
        }
        assertEq(_collat(isToken0).balanceOf(theBorrower), walletCollateral, "nothing is paid while the loan is open");
        assertEq(_debtToken(isToken0).balanceOf(theBorrower), walletDebt, "nothing is paid while the loan is open");
        LoanInfo memory loan = _loan(mine.id);
        assertEq(loan.tick, tick, "the yield does not move the loan's tick");
        assertEq(loan.collateral, mine.collateral, "the yield is not added to the loan's collateral");
        assertEq(_loan(twin.id).tick, tick, "the loan that is not lent sits on the same tick");
        assertEq(
            _p().calcPriceAtTick(tick, _multiplier(isToken0), _p().previewYieldAccumulator(isToken0), true),
            _p().calcPriceAtTick(tick, _multiplier(isToken0), RAY, true),
            "the collateral's yield does not enter the liquidation price"
        );
        {
            (bool repaid,) = _repay(theBorrower, mine.id, loan.amount, false);
            (bool twinRepaid,) = _repay(bob, twin.id, loan.amount, false);
            if (!repaid || !twinRepaid) {
                why = "repay did not land";
                return false;
            }
        }
        uint256 got = _collat(isToken0).balanceOf(theBorrower) - walletCollateral;
        {
            uint256 shares = _p().getSupplyPositionSharesOf(theBorrower, !isToken0);
            assertEq(shares, 0, "a side that can pay returns the lent collateral in tokens");
        }
        assertGe(got + 1, mine.collateral, "the lent collateral comes back whole");
        uint256 index = _p().previewYieldAccumulator(isToken0);
        bool visible = FixedPointMathLib.fullMulDiv(mine.collateral, index - RAY, RAY) >= 3;
        if (visible) assertGt(got, twin.collateral, "the yield is paid with the collateral when the loan is repaid");
        console2.log(
            string.concat("YIELD|", _sideName(s, isToken0), "|posted, returned, index growth in 1e9"),
            mine.collateral,
            got,
            (index - RAY) / 1e18
        );
        _check("after both repays");
        exercised_ = visible;
        if (!exercised_) why = "yield under three units";
    }

    function _lentCollateralComesBackInShares(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        (bool ok, Opened memory mine,, int24 tick) = _openLentPair(s, isToken0);
        if (!ok) return false;
        bool cSide = !isToken0;
        _ladder(carol, cSide, _cap(cSide), 8, 90);
        if (_headroom(cSide) * 10 >= uint256(mine.collateral) * 9) {
            why = "the collateral's side could not be borrowed to its limit";
            return false;
        }
        LoanInfo memory loan = _loan(mine.id);
        {
            uint256 snap = vm.snapshotState();
            (bool movedAway,, bytes4 moveErr,) = _move(theBorrower, mine.id, tick + 3);
            (bool unlent, bytes4 unlendErr) = _unlendCollateral(theBorrower, mine.id);
            vm.revertToState(snap);
            assertFalse(movedAway, "a loan whose collateral is lent cannot move its liquidation price");
            assertEq(moveErr, IUniPoolPairCore.UniPoolPairLoanCollateralLent.selector, "the refusal names the lend");
            assertFalse(unlent, "a collateral lent out to borrowers cannot be taken back without a repay");
            assertTrue(
                unlendErr == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                    || unlendErr == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "the refusal names the lent exit"
            );
        }
        {
            uint256 snap = vm.snapshotState();
            (bool cashOk, bytes4 err) = _repay(theBorrower, mine.id, loan.amount, true);
            vm.revertToState(snap);
            assertFalse(cashOk, "a repay that insists on tokens is refused while the collateral is lent out");
            assertTrue(
                err == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                    || err == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "the refusal names the lent exit"
            );
        }
        uint256 walletCollateral = _collat(isToken0).balanceOf(theBorrower);
        uint256 borrowedBefore = _borrowed(isToken0);
        (bool repaid,) = _repay(theBorrower, mine.id, loan.amount, false);
        assertTrue(repaid, "the borrower can always repay");
        assertEq(_collat(isToken0).balanceOf(theBorrower), walletCollateral, "no token comes back");
        (, uint128 shares, uint256 value) = _p().getSupplyPosition(theBorrower, cSide);
        assertGt(shares, 0, "the borrower receives shares of the lent side instead");
        assertGe(value + loan.collateralWedge + 2, mine.collateral, "the shares are worth the collateral");
        assertEq(_borrowed(isToken0), borrowedBefore - loan.amount, "the debt is closed");
        _check("after the repay in shares");
        console2.log(
            string.concat("SHARES|", _sideName(s, isToken0), "|collateral, value of the shares, left to the pool"),
            mine.collateral,
            value,
            loan.collateralWedge
        );
        exercised_ = true;
    }

    function _yieldTakenWithoutRepaying(Shape memory s, bool isToken0)
        internal
        returns (bool exercised_, uint256 gotMine_, uint256 gotTwin_, uint256 yield_)
    {
        (bool ok, Opened memory mine, Opened memory twin, int24 tick) = _openLentPair(s, isToken0);
        if (!ok) return (false, 0, 0, 0);
        if (!_earnYield(isToken0, 30 days) || !_active(mine.id) || !_active(twin.id)) {
            why = "no yield or loan became due";
            return (false, 0, 0, 0);
        }
        (exercised_, gotMine_, gotTwin_, yield_) = _unlendThenMoveBothOneTickCloser(s, isToken0, mine, twin, tick);
    }

    function _unlendThenMoveBothOneTickCloser(
        Shape memory s,
        bool isToken0,
        Opened memory mine,
        Opened memory twin,
        int24 tick
    ) internal returns (bool exercised_, uint256 gotMine_, uint256 gotTwin_, uint256 yield_) {
        (bool unlent,) = _unlendCollateral(theBorrower, mine.id);
        if (!unlent) {
            why = "collateral could not be unlent";
            return (false, 0, 0, 0);
        }
        yield_ = FixedPointMathLib.zeroFloorSub(_loan(mine.id).collateral, mine.collateral);
        if (yield_ == 0 || tick - 1 <= _frontier(isToken0)) {
            why = "no visible yield or no closer tick";
            return (false, 0, 0, 0);
        }
        {
            uint256 mineBefore = _collat(isToken0).balanceOf(theBorrower);
            uint256 twinBefore = _collat(isToken0).balanceOf(bob);
            (bool movedMine,,,) = _move(theBorrower, mine.id, tick - 1);
            (bool movedTwin,,,) = _move(bob, twin.id, tick - 1);
            if (!movedMine || !movedTwin) {
                why = "move refused";
                return (false, 0, 0, 0);
            }
            gotMine_ = _collat(isToken0).balanceOf(theBorrower) - mineBefore;
            gotTwin_ = _collat(isToken0).balanceOf(bob) - twinBefore;
        }
        assertTrue(_active(mine.id), "the loan is still open");
        _check("after the two moves");
        console2.log(
            string.concat("YIELD-WITHOUT-REPAY|", _sideName(s, isToken0), "|lent loan got, plain loan got, yield"),
            gotMine_,
            gotTwin_,
            yield_
        );
        exercised_ = true;
    }

    function _unlentYieldLeavesWithAOneTickMove(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        uint256 gotMine;
        uint256 gotTwin;
        uint256 yield;
        (exercised_, gotMine, gotTwin, yield) = _yieldTakenWithoutRepaying(s, isToken0);
        if (exercised_) assertEq(gotMine - gotTwin, yield, "the move hands the unlent yield to the borrower");
    }

    function _yieldPaidByTheRepay(bool isToken0, Opened memory mine) internal returns (bool inTokens_, uint256 yield_) {
        uint256 snap = vm.snapshotState();
        uint256 wallet = _collat(isToken0).balanceOf(theBorrower);
        (bool repaid,) = _repay(theBorrower, mine.id, _loan(mine.id).amount, false);
        uint256 got = _collat(isToken0).balanceOf(theBorrower) - wallet;
        inTokens_ = repaid && _p().getSupplyPositionSharesOf(theBorrower, !isToken0) == 0;
        if (inTokens_) _check("after the repay of the lent collateral");
        vm.revertToState(snap);
        yield_ = FixedPointMathLib.zeroFloorSub(got, mine.collateral);
    }

    function _yieldBackAtTheRepayOrAtTheUnlend(Shape memory s, bool isToken0) internal returns (YieldBack memory y_) {
        (bool ok, Opened memory mine, Opened memory twin, int24 tick) = _openLentPair(s, isToken0);
        if (!ok) return y_;
        uint256 wallet = _collat(isToken0).balanceOf(theBorrower);
        if (!_earnYield(isToken0, 30 days) || !_active(mine.id) || !_active(twin.id)) {
            why = "no yield or loan became due";
            return y_;
        }
        assertEq(
            _collat(isToken0).balanceOf(theBorrower),
            wallet,
            "nothing is paid while the collateral stays lent and the loan open"
        );
        assertEq(
            _loan(mine.id).collateral, mine.collateral, "the yield does not join the collateral while it stays lent"
        );
        y_.posted = mine.collateral;
        bool inTokens;
        (inTokens, y_.atTheRepay) = _yieldPaidByTheRepay(isToken0, mine);
        if (!inTokens) {
            why = "the repay does not return tokens";
            return y_;
        }
        (y_.ok, y_.lentGot, y_.plainGot, y_.atTheUnlend) =
            _unlendThenMoveBothOneTickCloser(s, isToken0, mine, twin, tick);
        if (!y_.ok) return y_;
        console2.log(
            string.concat(
                "YIELD-BACK|", _sideName(s, isToken0), "|posted, yield paid by a repay, yield joined at the unlend"
            ),
            y_.posted,
            y_.atTheRepay,
            y_.atTheUnlend
        );
    }

    function _roundTrip(bool isToken0, uint256 amount, int24 tick, uint256 waitSecs) internal returns (Trip memory t_) {
        uint256 c0 = _collat(isToken0).balanceOf(theBorrower);
        uint256 d0 = _debtToken(isToken0).balanceOf(theBorrower);
        uint256 g = gasleft();
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        t_.gasBorrow = g - gasleft();
        if (!o.ok) return t_;
        if (waitSecs != 0) _nextBlock(waitSecs);
        g = gasleft();
        (bool repaid,) = _repay(theBorrower, o.id, amount, false);
        t_.gasRepay = g - gasleft();
        t_.ok = repaid;
        t_.collateralCost = c0 - _collat(isToken0).balanceOf(theBorrower);
        t_.debtCost = d0 - _debtToken(isToken0).balanceOf(theBorrower);
    }

    function _loanFeePips(bool isToken0) internal view returns (uint256 pips_) {
        (uint24 fee0, uint24 fee1) = _p().getProtocolLoanFeesPips();
        pips_ = isToken0 ? fee0 : fee1;
    }

    function _assertTheFeeFollowsItsRate(bool isToken0, uint256 amount, int24 tick, uint256 fee, uint256 pips)
        internal
    {
        uint24 other = pips == FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS
            ? DefaultPairConfig.PROTOCOL_LOAN_FEE_PIPS
            : FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS;
        uint256 snap = vm.snapshotState();
        _setLoanFee(isToken0, other);
        Opened memory o = _probe(carol, isToken0, amount, tick);
        vm.revertToState(snap);
        if (!o.ok) return;
        assertApproxEqAbs(
            (o.paid - o.collateral) * pips, fee * other, pips + other, "the opening fee is the loan times its rate"
        );
    }

    function _feeRead(bool cSide) internal view returns (FeeRead memory r_) {
        r_.fees = _protocolFees(cSide);
        (r_.ownerless,) = _p().getRoundingSurplus(cSide);
    }

    function _assertTheProtocolBooksTheFeeRoundedDown(bool cSide, FeeRead memory before, uint256 fee) internal view {
        FeeRead memory afterBorrow = _feeRead(cSide);
        before.booked = afterBorrow.fees - before.fees;
        assertLe(before.booked, fee, "the protocol books the opening fee rounded down");
        assertLe(fee - before.booked, 1, "the protocol books the opening fee, short of one unit at most");
        assertEq(
            afterBorrow.ownerless - before.ownerless,
            int256(fee - before.booked),
            "the unit the protocol does not book goes to the ownerless surplus"
        );
    }

    function _openingFeeGoesToTheProtocol(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 3;
        uint256 amount = FixedPointMathLib.min(40 * _smallAmount(isToken0), _room(tick, isToken0) / 3);
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        uint256 pips = _loanFeePips(isToken0);
        if (knobs.groups & K_LOAN_FEE == 0) {
            assertEq(
                pips, DefaultPairConfig.PROTOCOL_LOAN_FEE_PIPS, "the opening fee of the test configuration is 0.01%"
            );
        }
        Opened memory o;
        uint256 fee;
        {
            bool cSide = !isToken0;
            pair.stabilize();
            FeeRead memory before = _feeRead(cSide);
            (uint256 r0, uint256 r1) = _p().getReserves();
            uint256 snap = vm.snapshotState();
            o = _borrow(theBorrower, isToken0, amount, tick);
            if (!o.ok) {
                why = "loan refused";
                return false;
            }
            fee = o.paid - o.collateral;
            if (pips == 0) assertEq(fee, 0, "with the opening fee at zero a loan costs its collateral only");
            else assertGt(fee, 0, "opening a loan costs a fee, paid in the collateral token");
            _assertTheProtocolBooksTheFeeRoundedDown(cSide, before, fee);
            {
                (uint256 r0After, uint256 r1After) = _p().getReserves();
                assertEq(r0After, r0, "the liquidity providers' reserve does not take the fee");
                assertEq(r1After, r1, "the liquidity providers' reserve does not take the fee");
            }
            uint256 collectorBefore = _collat(isToken0).balanceOf(feeCollector);
            pair.distributeProtocolFees();
            assertGe(
                _collat(isToken0).balanceOf(feeCollector) - collectorBefore,
                before.booked,
                "the fee collector receives it"
            );
            _check("after the fee left");
            vm.revertToState(snap);
        }
        {
            Opened memory twice = _probe(bob, isToken0, 2 * amount, tick);
            if (twice.ok) {
                assertApproxEqAbs(twice.paid - twice.collateral, 2 * fee, 1, "twice the loan, twice the fee");
            }
        }
        Trip memory paying = _tripProbe(isToken0, amount, tick, 0);
        _assertTheFeeFollowsItsRate(isToken0, amount, tick, fee, pips);
        _setLoanFee(isToken0, 0);
        {
            Opened memory free = _probe(carol, isToken0, amount, tick);
            assertTrue(free.ok, "the loan opens without a fee");
            assertEq(free.paid, free.collateral, "at a zero rate nothing but the collateral is paid");
        }
        Trip memory sameBlock = _tripProbe(isToken0, amount, tick, 0);
        Trip memory nextBlock = _tripProbe(isToken0, amount, tick, 12);
        if (!paying.ok || !sameBlock.ok || !nextBlock.ok) {
            why = "round trip did not land";
            return false;
        }
        assertEq(paying.collateralCost, fee, "with the fee, a loan opened and repaid at once costs the fee");
        assertEq(sameBlock.collateralCost, 0, "without the fee, a loan opened and repaid costs no collateral");
        assertEq(nextBlock.collateralCost, 0, "without the fee, a loan opened and repaid costs no collateral");
        assertLe(sameBlock.debtCost, 4, "without the fee, a loan opened and repaid at once costs rounding only");
        assertGe(nextBlock.debtCost, sameBlock.debtCost, "one block later the interest of the block is added");
        console2.log(
            string.concat(
                "ROUND-TRIP|",
                _sideName(s, isToken0),
                "|borrowed ",
                _n(amount),
                "|collateral ",
                _n(o.collateral),
                "|fee ",
                _n(fee),
                "|opening fee pips ",
                _n(pips),
                "|fee in 1e-8 of the collateral ",
                _n(fee * 1e8 / o.collateral),
                "|no fee same block costs in the borrowed token ",
                _n(sameBlock.debtCost),
                "|no fee next block ",
                _n(nextBlock.debtCost),
                "|gas borrow ",
                _n(sameBlock.gasBorrow),
                "|gas repay ",
                _n(sameBlock.gasRepay)
            )
        );
        exercised_ = true;
    }

    function _tripProbe(bool isToken0, uint256 amount, int24 tick, uint256 waitSecs) internal returns (Trip memory t_) {
        uint256 snap = vm.snapshotState();
        t_ = _roundTrip(isToken0, amount, tick, waitSecs);
        if (t_.ok) _check("after a loan opened and repaid");
        vm.revertToState(snap);
    }

    function _burnPasses(address who, uint256 lpAmount) internal returns (bool ok_) {
        if (lpAmount == 0) return true;
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        try pair.burn(lpAmount, who) {
            ok_ = true;
        } catch { }
        vm.revertToState(snap);
    }

    function _maxBurnBps(address who) internal returns (uint256 bps_) {
        uint256 balance = lpOf(address(pair)).balanceOf(who);
        if (_burnPasses(who, balance)) return 10_000;
        uint256 lo;
        uint256 hi = 10_000;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_burnPasses(who, balance * mid / 10_000)) lo = mid;
            else hi = mid;
        }
        bps_ = lo;
    }

    function _blockingMeasure(Shape memory s, bool isToken0, bool raised) internal returns (bool exercised_) {
        _open(s, raised, false);
        {
            uint256 lendAssets = _reserve(isToken0) / 5;
            vm.prank(theLender);
            try pair.lendAssets(isToken0, uint128(lendAssets), address(0)) { }
            catch {
                why = "lend refused";
                return false;
            }
        }
        _nextBlock(12);
        pair.updateState();
        Blocking memory m;
        m.burnBefore = _maxBurnBps(lp);
        m.unlendBefore = _p().getMaxUnlendAssets(theLender, isToken0);
        m.collateralBefore = _collat(isToken0).balanceOf(theBorrower);
        m.debtBefore = _debtToken(isToken0).balanceOf(theBorrower);
        m.feesBefore = _protocolFees(!isToken0);
        LoanId[] memory ids = new LoanId[](120);
        uint256[] memory amounts = new uint256[](120);
        {
            int24 base = _frontier(isToken0);
            uint256 minAmount = _minAmount(isToken0);
            for (uint256 k = 1; k <= 240 && m.n < 120; ++k) {
                if (_headroom(isToken0) < minAmount) break;
                int24 tick = base + int24(int256(k));
                uint256 room = _room(tick, isToken0);
                if (room < minAmount) continue;
                Opened memory o = _borrow(theBorrower, isToken0, room, tick);
                if (!o.ok) continue;
                (ids[m.n], amounts[m.n]) = (o.id, room);
                ++m.n;
            }
        }
        if (m.n == 0) {
            why = "no loan admitted";
            return false;
        }
        m.borrowed = _borrowed(isToken0);
        m.locked = m.collateralBefore - _collat(isToken0).balanceOf(theBorrower);
        m.fees = _protocolFees(!isToken0) - m.feesBefore;
        m.burnDuring = _maxBurnBps(lp);
        m.unlendDuring = _p().getMaxUnlendAssets(theLender, isToken0);
        assertLe(m.burnDuring, m.burnBefore, "borrowing never widens what a liquidity provider can withdraw");
        assertLe(m.unlendDuring, m.unlendBefore, "borrowing never widens what a lender can withdraw");
        {
            uint256 held = vm.snapshotState();
            _nextBlock(12);
            for (uint256 i; i < m.n; ++i) {
                _repay(theBorrower, ids[i], amounts[i], false);
            }
            m.heldCost = m.debtBefore - _debtToken(isToken0).balanceOf(theBorrower);
            vm.revertToState(held);
        }
        for (uint256 i; i < m.n; ++i) {
            _repay(theBorrower, ids[i], amounts[i], false);
        }
        m.collateralCost = m.collateralBefore - _collat(isToken0).balanceOf(theBorrower);
        m.debtCost = m.debtBefore - _debtToken(isToken0).balanceOf(theBorrower);
        assertGe(m.collateralCost, m.fees, "blocking for one block costs the opening fees");
        assertLe(m.collateralCost - m.fees, m.n, "the protocol books each opening fee short of one unit at most");
        assertEq(_maxBurnBps(lp), m.burnBefore, "once repaid the liquidity provider withdraws as before");
        _check("after the loans were repaid");
        console2.log(
            string.concat(
                string.concat(
                    "BLOCKING|",
                    raised ? "largest limits|" : "default limits|",
                    _sideName(s, isToken0),
                    "|loans ",
                    _n(m.n),
                    "|borrowed bps of reserve ",
                    _n(_bps(m.borrowed, _reserve(isToken0))),
                    "|collateral locked ",
                    _n(m.locked)
                ),
                string.concat(
                    "|burnable bps before ",
                    _n(m.burnBefore),
                    "|during ",
                    _n(m.burnDuring),
                    "|unlendable before ",
                    _n(m.unlendBefore),
                    "|during ",
                    _n(m.unlendDuring),
                    "|opening fee pips ",
                    _n(_loanFeePips(isToken0))
                ),
                string.concat(
                    "|cost in opening fees ",
                    _n(m.collateralCost),
                    "|cost in the borrowed token ",
                    _n(m.debtCost),
                    "|borrowed ",
                    _n(m.borrowed),
                    "|interest of one more block ",
                    _n(m.heldCost)
                )
            )
        );
        exercised_ = true;
    }

    function _blockingAtDefaultLimits(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        exercised_ = _blockingMeasure(s, isToken0, false);
    }

    function _blockingAtLargestLimits(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        exercised_ = _blockingMeasure(s, isToken0, true);
    }

    function _storageOfPair(Vm.AccountAccess[] memory accesses)
        internal
        view
        returns (Vm.AccountAccess[] memory kept_)
    {
        kept_ = _storageOf(accesses, address(pair));
    }

    function _closeLev(Lev memory l, bool ingest) internal {
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (l.pairState, l.pairWrites) = netStorageWrites(_storageOfPair(accesses));
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.Swap.selector) {
                l.swapData = keccak256(logs[i].data);
                SwapFlowData memory flow = abi.decode(logs[i].data, (SwapFlowData));
                l.swapOut = flow.amountOut;
                l.swapFee = uint256(flow.lpFee) + flow.makerFee + flow.protocolFee;
            }
            if (topic == IUniPoolPairCore.OrderFilled.selector) {
                l.fills = keccak256(abi.encode(l.fills, logs[i].topics, logs[i].data));
                ++l.fillCount;
            }
            if (topic == IUniPoolPairCore.Loan.selector) l.loanData = keccak256(logs[i].data);
        }
        if (ingest) LoanBook.ingest(LoanBook.BOOK, address(pair), logs);
    }

    function _oneLoan(uint128 debt, int24 tick) internal pure returns (LoanParams[] memory loans_) {
        loans_ = new LoanParams[](1);
        loans_[0] = LoanParams({ amountOut: debt, liquidationTick: tick, maxCollateralIn: type(uint128).max });
    }

    function _leverageByHand(bool isToken0, uint128 debt, int24 tick) internal returns (Lev memory l_, uint256 paid_) {
        BorrowMultipleParams memory params = _batch(isToken0, _oneLoan(debt, tick), theBorrower, theBorrower);
        MockERC20Flex c = _collat(isToken0);
        uint256 before = c.balanceOf(theBorrower);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.startPrank(theBorrower);
        try pair.borrow(params) returns (LoanId[] memory, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            paid_ = before - c.balanceOf(theBorrower);
            try pair.swap(
                SwapParams({ amountIn: debt, amountOut: 0, isToken0Out: !isToken0, to: theBorrower, callBackData: "" })
            ) {
                l_.ok = true;
            } catch { }
        } catch { }
        vm.stopPrank();
        _closeLev(l_, false);
    }

    function _leverageThroughTheRouter(bool isToken0, uint128 debt, int24 tick, uint256 flashAmount)
        internal
        returns (Lev memory l_)
    {
        address c = address(_collat(isToken0));
        address d = address(_debtToken(isToken0));
        address permit2 = address(router.getPermit2());
        vm.prank(theBorrower);
        _collat(isToken0).approve(permit2, type(uint256).max);
        bytes[] memory sub = new bytes[](3);
        sub[0] = abi.encode(
            address(pair),
            _batch(isToken0, _oneLoan(debt, tick), ActionConstants.MSG_SENDER, ActionConstants.ADDRESS_THIS),
            IUniPoolModule.PaymentType.Transfer
        );
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (d, address(pair), c);
        sub[1] = abi.encode(
            uint256(debt), uint128(0), path, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.Transfer
        );
        sub[2] = abi.encode(c, flashAmount, type(uint160).max);
        bytes[] memory outer = new bytes[](3);
        outer[0] = abi.encode(address(pair), c, flashAmount, abi.encodePacked(CMD_BORROW, CMD_SWAP_IN, CMD_TOP_UP), sub);
        outer[1] = abi.encode(d, ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        outer[2] = abi.encode(c, ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        bytes memory commands = abi.encodePacked(CMD_FLASH, CMD_SWEEP, CMD_SWEEP);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(theBorrower);
        try router.execute(commands, outer) {
            l_.ok = true;
        } catch (bytes memory reason) {
            console2.log(string.concat("ROUTED-REVERT|", vm.toString(reason)));
        }
        _closeLev(l_, true);
    }

    function _leverageSwapIsAPlainSwap(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        _walls(3, 2000, !isToken0, true);
        int24 tick = _frontier(isToken0) + 4;
        uint128 debt = uint128(FixedPointMathLib.min(_reserve(isToken0) / 40, _room(tick, isToken0) / 2));
        if (debt < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        uint256 snap = vm.snapshotState();
        (Lev memory hand, uint256 paid) = _leverageByHand(isToken0, debt, tick);
        if (hand.ok) _check("after the leverage by hand");
        vm.revertToState(snap);
        if (!hand.ok) {
            why = "the hand-made sequence did not land";
            return false;
        }
        uint256 walletBefore = _collat(isToken0).balanceOf(theBorrower);
        Lev memory routed = _leverageThroughTheRouter(isToken0, debt, tick, paid);
        assertTrue(routed.ok, "the routed leverage lands where the hand-made sequence does");
        assertEq(routed.swapData, hand.swapData, "the swap of a leverage is the swap made by hand: amounts and fees");
        assertEq(routed.fillCount, hand.fillCount, "the same number of orders filled");
        assertEq(routed.fills, hand.fills, "the same orders filled, for the same amounts");
        assertEq(routed.loanData, hand.loanData, "the same loan");
        assertEq(routed.pairWrites, hand.pairWrites, "the pair ends with the same number of slots changed");
        assertEq(routed.pairState, hand.pairState, "the pair ends in the same state");
        assertEq(
            walletBefore - _collat(isToken0).balanceOf(theBorrower),
            paid - hand.swapOut,
            "the borrower puts up the collateral less what the swap brought"
        );
        assertEq(_collat(isToken0).balanceOf(address(router)), 0, "the router keeps nothing");
        assertEq(_debtToken(isToken0).balanceOf(address(router)), 0, "the router keeps nothing");
        _check("after the routed leverage");
        console2.log(
            string.concat("LEVERAGE|", _sideName(s, isToken0), "|orders filled, swap out, swap fees"),
            hand.fillCount,
            hand.swapOut,
            hand.swapFee
        );
        exercised_ = true;
        if (hand.fillCount == 0) why = "ran with no order on the swap's way";
    }

    function _marginMovesBothWays(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 5;
        Opened memory o;
        {
            uint256 amount = FixedPointMathLib.min(20 * _smallAmount(isToken0), _room(tick, isToken0) / 3);
            if (amount < _minAmount(isToken0)) {
                why = "no room";
                return false;
            }
            o = _borrow(theBorrower, isToken0, amount, tick);
        }
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        _nextBlock(12);
        pair.updateState();
        LoanInfo memory before = _loan(o.id);
        uint256 fees0 = _protocolFees(true);
        uint256 fees1 = _protocolFees(false);
        uint256 debtWallet = _debtToken(isToken0).balanceOf(theBorrower);
        uint128 collateralUp;
        {
            int24 away = tick + _ticksFor(0.02e18);
            uint256 walletUp = _collat(isToken0).balanceOf(theBorrower);
            bool up;
            (up, collateralUp,,) = _move(theBorrower, o.id, away);
            if (!up) {
                why = "move away refused";
                return false;
            }
            assertGt(collateralUp, before.collateral, "moving the liquidation price away adds collateral");
            assertEq(
                walletUp - _collat(isToken0).balanceOf(theBorrower),
                collateralUp - before.collateral,
                "moving away costs exactly the collateral added"
            );
            {
                LoanInfo memory moved = _loan(o.id);
                assertEq(moved.tick, away, "the loan sits on its new tick");
                assertEq(moved.amount, before.amount, "the debt is unchanged");
                assertEq(moved.scaledDebt, before.scaledDebt, "the debt is unchanged");
            }
            assertGt(
                _tickPrice(away, isToken0, true), _tickPrice(tick, isToken0, true), "the liquidation price moved away"
            );
            _check("after the move away");
        }
        int24 closer = tick - 2;
        uint256 wallet = _collat(isToken0).balanceOf(theBorrower);
        (bool down, uint128 collateralDown,,) = _move(theBorrower, o.id, closer);
        if (!down) {
            why = "move closer refused";
            return false;
        }
        assertLt(collateralDown, before.collateral, "moving the liquidation price closer frees collateral");
        assertEq(
            _collat(isToken0).balanceOf(theBorrower) - wallet,
            collateralUp - collateralDown,
            "moving closer pays back exactly the collateral freed"
        );
        assertEq(_loan(o.id).tick, closer, "the loan sits on its new tick");
        assertEq(_loan(o.id).scaledDebt, before.scaledDebt, "the debt is unchanged");
        assertEq(_protocolFees(true), fees0, "moving charges no opening fee");
        assertEq(_protocolFees(false), fees1, "moving charges no opening fee");
        assertEq(_debtToken(isToken0).balanceOf(theBorrower), debtWallet, "moving settles no interest");
        _check("after the move closer");
        exercised_ = true;
    }

    function _movingCloserObeysANewLoansLimits(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, false, false);
        int24 base = _frontier(isToken0);
        (, int24 full) = UniPoolPairTicks._calcTickRangeBounds(base + 1, grid);
        (, int24 next) = UniPoolPairTicks._calcTickRangeBounds(full, grid);
        int24 home = next + 2 * (next - full) + 1;
        uint256 amount = _smallAmount(isToken0);
        if (_room(home, isToken0) < amount || _room(base + 1, isToken0) < amount) {
            why = "no room";
            return false;
        }
        Opened memory mine = _borrow(theBorrower, isToken0, amount, home);
        Opened memory low = _borrow(theBorrower, isToken0, amount, base + 1);
        if (!mine.ok || !low.ok) {
            why = "loan refused";
            return false;
        }
        {
            uint256 snap = vm.snapshotState();
            (bool inside,, bytes4 err,) = _move(theBorrower, mine.id, base);
            vm.revertToState(snap);
            assertFalse(inside, "a loan cannot be moved inside the gap around the price");
            assertEq(err, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "the refusal names the tick");
            assertEq(_probe(bob, isToken0, amount, base).err, err, "a new loan is refused the same way");
        }
        (uint256 onTick, uint256 inRange) = _rooms(full, isToken0);
        {
            uint256 x = FixedPointMathLib.min(onTick, inRange);
            if (x + 2 * amount > _headroom(isToken0)) {
                why = "the global limit binds before the tick's";
                return false;
            }
            if (x < _minAmount(isToken0) || !_borrow(carol, isToken0, x, full).ok) {
                why = "the tick could not be filled";
                return false;
            }
        }
        uint256 checks;
        if (onTick <= inRange) checks += _assertMoveRefusedAsANewLoan(mine.id, isToken0, amount, full) ? 1 : 0;
        if (onTick <= inRange) {
            uint256 snap = vm.snapshotState();
            (bool rescued,, bytes4 upErr,) = _move(theBorrower, low.id, full);
            vm.revertToState(snap);
            assertFalse(rescued, "a loan cannot be moved away onto a full tick either");
            assertEq(upErr, IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, "the tick's limit refuses");
            ++checks;
        }
        for (int24 t = full + 1; t < next; ++t) {
            uint256 room = _room(t, isToken0);
            if (room >= _minAmount(isToken0)) _borrow(carol, isToken0, room, t);
        }
        (, uint256 groupLeft) = _rooms(next - 1, isToken0);
        if (groupLeft < amount && _headroom(isToken0) >= amount) {
            checks += _assertMoveRefusedAsANewLoan(mine.id, isToken0, amount, next - 1) ? 1 : 0;
        }
        if (knobs.groups == 0 || _room(home - 1, isToken0) >= amount) {
            (bool free,,,) = _move(theBorrower, mine.id, home - 1);
            assertTrue(free, "a tick with room takes the loan");
        }
        _check("after the moves");
        exercised_ = checks != 0;
        if (!exercised_) why = "no limit bound";
    }

    function _assertMoveRefusedAsANewLoan(LoanId id, bool isToken0, uint256 amount, int24 tick)
        internal
        returns (bool checked_)
    {
        uint256 snap = vm.snapshotState();
        (bool ok,, bytes4 err, bytes memory ret) = _move(theBorrower, id, tick);
        vm.revertToState(snap);
        Opened memory fresh = _probe(bob, isToken0, amount, tick);
        assertFalse(ok, "a loan cannot be moved closer onto a full tick or group");
        assertEq(err, IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, "the limit refuses the move");
        assertFalse(fresh.ok, "a new loan is refused there too");
        assertEq(keccak256(ret), keccak256(fresh.ret), "the move is refused exactly as a new loan is");
        checked_ = true;
    }

    function _bookOf(bool isToken0, LoanParams[] memory loans, LoanId firstId, uint256 walletC, uint256 walletD)
        internal
        view
        returns (Book memory b_)
    {
        b_.paid = walletC - _collat(isToken0).balanceOf(theBorrower);
        b_.received = _debtToken(isToken0).balanceOf(theBorrower) - walletD;
        b_.borrowed = _borrowed(isToken0);
        (, uint128 collateralBalance,,,,) = _p().getSideLedger(!isToken0);
        b_.collateral = collateralBalance;
        for (uint256 i; i < loans.length; ++i) {
            b_.ticks = keccak256(abi.encode(b_.ticks, _tickHash(loans[i].liquidationTick, isToken0)));
            LoanInfo memory loan = _loan(LoanId.wrap(LoanId.unwrap(firstId) + i));
            b_.loans = keccak256(
                abi.encode(b_.loans, loan.owner, loan.tick, loan.amount, loan.collateral, loan.scaledDebt, loan.isLent)
            );
        }
    }

    function _fourLoans(bool isToken0) internal returns (LoanParams[] memory loans_, bool ok_) {
        int24 base = _frontier(isToken0);
        loans_ = new LoanParams[](4);
        ok_ = true;
        for (uint256 i; i < 4; ++i) {
            int24 tick = base + 2 + int24(int256(3 * i));
            uint256 amount = FixedPointMathLib.min((i + 2) * _smallAmount(isToken0) + i, _room(tick, isToken0) / 3);
            if (amount < _minAmount(isToken0)) ok_ = false;
            loans_[i] =
                LoanParams({ amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max });
        }
    }

    function _batchBooksItsSingleLoans(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        (LoanParams[] memory loans, bool sized) = _fourLoans(isToken0);
        if (!sized) {
            why = "no room";
            return false;
        }
        LoanId firstId = _p().getNextLoanId();
        uint256 walletC = _collat(isToken0).balanceOf(theBorrower);
        uint256 walletD = _debtToken(isToken0).balanceOf(theBorrower);
        uint256 snap = vm.snapshotState();
        bool singlesOk = true;
        for (uint256 i; i < loans.length; ++i) {
            if (!_borrow(theBorrower, isToken0, loans[i].amountOut, loans[i].liquidationTick).ok) singlesOk = false;
        }
        Book memory singles;
        if (singlesOk) {
            singles = _bookOf(isToken0, loans, firstId, walletC, walletD);
            _check("after the single loans");
        }
        vm.revertToState(snap);
        bool batchOk;
        vm.startPrank(theBorrower);
        try pair.borrow(_batch(isToken0, loans, theBorrower, theBorrower)) returns (
            LoanId[] memory, uint128, bytes memory batch
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            batchOk = true;
        } catch { }
        vm.stopPrank();
        assertEq(batchOk, singlesOk, "the batch lands exactly when its loans do one by one");
        if (!batchOk) {
            why = "loans refused";
            return false;
        }
        Book memory batched = _bookOf(isToken0, loans, firstId, walletC, walletD);
        assertEq(batched.loans, singles.loans, "the batch books the loans made one by one");
        assertEq(batched.ticks, singles.ticks, "the batch books the same ticks");
        assertEq(batched.borrowed, singles.borrowed, "the same total borrowed");
        assertEq(batched.collateral, singles.collateral, "the same collateral held");
        assertEq(batched.received, singles.received, "the borrower receives the same");
        assertLe(batched.paid, singles.paid, "the batch never pays more than the single loans");
        assertLe(
            singles.paid - batched.paid, loans.length - 1, "the batch saves at most one unit of fee per extra loan"
        );
        _check("after the batch");
        exercised_ = true;
    }

    function _routedBorrowBooksTheDirectBorrow(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        (LoanParams[] memory loans, bool sized) = _fourLoans(isToken0);
        if (!sized) {
            why = "no room";
            return false;
        }
        LoanId firstId = _p().getNextLoanId();
        uint256 walletC = _collat(isToken0).balanceOf(theBorrower);
        uint256 walletD = _debtToken(isToken0).balanceOf(theBorrower);
        vm.prank(theBorrower);
        _collat(isToken0).approve(address(router), type(uint256).max);
        uint256 snap = vm.snapshotState();
        Lev memory direct;
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.startPrank(theBorrower);
        try pair.borrow(_batch(isToken0, loans, theBorrower, theBorrower)) returns (
            LoanId[] memory, uint128, bytes memory batch
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            direct.ok = true;
        } catch { }
        vm.stopPrank();
        _closeLev(direct, false);
        Book memory directBook;
        if (direct.ok) directBook = _bookOf(isToken0, loans, firstId, walletC, walletD);
        vm.revertToState(snap);
        Lev memory routed;
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(pair),
            _batch(isToken0, loans, ActionConstants.MSG_SENDER, ActionConstants.MSG_SENDER),
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(theBorrower);
        try router.execute(CMD_BORROW, inputs) {
            routed.ok = true;
        } catch { }
        _closeLev(routed, true);
        assertEq(routed.ok, direct.ok, "the routed borrow lands exactly when the direct one does");
        if (!direct.ok) {
            why = "loans refused";
            return false;
        }
        Book memory routedBook = _bookOf(isToken0, loans, firstId, walletC, walletD);
        assertEq(routed.pairState, direct.pairState, "the pair ends in the same state");
        assertEq(routed.pairWrites, direct.pairWrites, "the pair ends with the same number of slots changed");
        assertEq(routedBook.loans, directBook.loans, "the same loans, owned by the borrower");
        assertEq(routedBook.paid, directBook.paid, "the borrower pays the same");
        assertEq(routedBook.received, directBook.received, "the borrower receives the same");
        _check("after the routed borrow");
        exercised_ = true;
    }

    function _moveAgainstCloseAndReopen(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 8;
        Opened memory o;
        {
            uint256 amount = FixedPointMathLib.min(20 * _smallAmount(isToken0), _room(tick, isToken0) / 3);
            if (amount < _minAmount(isToken0)) {
                why = "no room";
                return false;
            }
            o = _borrow(theBorrower, isToken0, amount, tick);
        }
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        _ladder(carol, isToken0, _cap(isToken0) / 2, 12, 60);
        _nextBlock(20 days);
        pair.updateState();
        if (!_active(o.id)) {
            why = "loan became due";
            return false;
        }
        int24 dest;
        {
            int24 frontier = _frontier(isToken0);
            dest = tick - 2 > frontier ? tick - 2 : tick + 3;
        }
        LoanInfo memory before = _loan(o.id);
        uint256 debtWallet = _debtToken(isToken0).balanceOf(theBorrower);
        uint128 collateralMoved;
        {
            uint256 snap = vm.snapshotState();
            bool moved;
            (moved, collateralMoved,,) = _move(theBorrower, o.id, dest);
            bool interestSettled = _debtToken(isToken0).balanceOf(theBorrower) != debtWallet;
            uint128 scaledAfter = moved ? _loan(o.id).scaledDebt : 0;
            if (moved) _check("after the move");
            vm.revertToState(snap);
            if (!moved) {
                why = "move refused";
                return false;
            }
            assertFalse(interestSettled, "a move settles no interest");
            assertEq(scaledAfter, before.scaledDebt, "a move keeps the debt as it is");
        }
        {
            (bool repaid,) = _repay(theBorrower, o.id, before.amount, false);
            if (!repaid) {
                why = "repay did not land";
                return false;
            }
        }
        uint256 debtNow = debtWallet - _debtToken(isToken0).balanceOf(theBorrower);
        assertGt(debtNow, before.amount, "closing pays the interest so far");
        Opened memory reopened = _borrow(theBorrower, isToken0, debtNow, dest);
        if (!reopened.ok) {
            why = "reopen refused";
            return false;
        }
        uint256 gap = collateralMoved > reopened.collateral
            ? collateralMoved - reopened.collateral
            : reopened.collateral - collateralMoved;
        assertLe(
            gap * debtNow,
            (uint256(reopened.collateral) / 1e15 + 3) * debtNow + 3 * uint256(reopened.collateral),
            "a moved loan holds what a loan reopened there posts, to a unit of the debt and of the price"
        );
        if (_loanFeePips(isToken0) == 0) {
            assertEq(reopened.paid, reopened.collateral, "with the opening fee at zero reopening costs no fee either");
        } else {
            assertGt(reopened.paid, reopened.collateral, "reopening pays the opening fee again");
        }
        _check("after the reopen");
        console2.log(
            string.concat(
                "MOVE-OR-REOPEN|",
                _sideName(s, isToken0),
                "|collateral after the move ",
                _n(collateralMoved),
                "|collateral of the reopened loan ",
                _n(reopened.collateral),
                "|opening fee paid again ",
                _n(reopened.paid - reopened.collateral),
                "|interest paid at the close ",
                _n(debtNow - before.amount)
            )
        );
        exercised_ = true;
    }

    function _collateralAt(bool isToken0, uint16 penaltyBps, uint256 amount, int24 tick)
        internal
        returns (bool ok_, uint256 collateral_)
    {
        try factory.setLiquidationPenaltyBps(penaltyBps, _pairList()) { }
        catch {
            return (false, 0);
        }
        assertEq(_p().getLiquidationPenaltyBps(), penaltyBps, "the pair holds the penalty the factory set");
        Opened memory o = _probe(theBorrower, isToken0, amount, tick);
        (ok_, collateral_) = (o.ok, o.collateral);
    }

    function _collateralFollowsThePenalty(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        if (!_setPenaltyAndFees(_kFees(DefaultPairConfig.LIQUIDATION_PENALTY_BPS, 1, 0))) {
            why = "swap fee refused";
            return false;
        }
        int24 tick = _frontier(isToken0) + 2 + _ticksFor(0.03e18);
        uint256 amount = FixedPointMathLib.min(7 * _smallAmount(isToken0) + 1, _room(tick, isToken0) / 2);
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        uint16[5] memory penalties = [
            uint16(1),
            501,
            DefaultPairConfig.LIQUIDATION_PENALTY_BPS,
            FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS,
            probePenaltyBps
        ];
        uint256[5] memory posted;
        for (uint256 i; i < 5; ++i) {
            (bool ok, uint256 collateral) = _collateralAt(isToken0, penalties[i], amount, tick);
            if (ok) posted[i] = collateral;
        }
        uint256 compared = _assertInTheRatioOfOnePlusThePenalty(penalties, posted);
        console2.log(
            string.concat(
                "COLLATERAL-PENALTY|",
                _sideName(s, isToken0),
                "|borrowed ",
                _n(amount),
                "|at 0.01% ",
                _n(posted[0]),
                "|at 5.01% ",
                _n(posted[1]),
                "|at 15% ",
                _n(posted[2]),
                "|at 40% ",
                _n(posted[3]),
                "|at the drawn penalty ",
                _n(posted[4])
            )
        );
        exercised_ = compared != 0;
        if (!exercised_) why = "loans refused";
    }

    function _assertInTheRatioOfOnePlusThePenalty(uint16[5] memory penalties, uint256[5] memory posted)
        internal
        pure
        returns (uint256 compared_)
    {
        for (uint256 i; i < 5; ++i) {
            for (uint256 j = i + 1; j < 5; ++j) {
                if (posted[i] == 0 || posted[j] == 0) continue;
                assertApproxEqAbs(
                    posted[i] * (BPS + penalties[j]),
                    posted[j] * (BPS + penalties[i]),
                    2 * BPS + penalties[i] + penalties[j],
                    "the collateral is the amount at the tick's price times one plus the penalty"
                );
                if (penalties[j] > penalties[i]) {
                    assertGe(posted[j], posted[i], "a higher penalty never asks for less collateral");
                }
                ++compared_;
            }
        }
    }

    function _moveAfterAPenaltyChange(Shape memory s, bool isToken0, uint16 newPenalty, bool away)
        internal
        returns (Shift memory r_)
    {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 6;
        int24 dest = away ? tick + 1 : tick - 1;
        r_.amount = FixedPointMathLib.min(
            20 * _smallAmount(isToken0), FixedPointMathLib.min(_room(tick, isToken0), _room(dest, isToken0)) / 3
        );
        if (r_.amount < _minAmount(isToken0)) {
            why = "no room";
            return r_;
        }
        Opened memory o = _borrow(theBorrower, isToken0, r_.amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return r_;
        }
        try factory.setLiquidationPenaltyBps(newPenalty, _pairList()) { }
        catch {
            why = "penalty refused";
            return r_;
        }
        LoanInfo memory held = _loan(o.id);
        assertEq(held.collateral, o.collateral, "a new penalty leaves an open loan's collateral as it is");
        assertEq(held.tick, tick, "a new penalty leaves an open loan's liquidation price as it is");
        pair.liquidate();
        assertTrue(_active(o.id), "a new penalty liquidates nothing");
        Opened memory fresh = _probe(bob, isToken0, r_.amount, dest);
        if (!fresh.ok) {
            why = "a new loan is refused at the destination";
            return r_;
        }
        uint256 wallet = _collat(isToken0).balanceOf(theBorrower);
        (bool moved, uint128 collateralAfter,,) = _move(theBorrower, o.id, dest);
        if (!moved) {
            why = "move refused";
            return r_;
        }
        uint256 walletAfter = _collat(isToken0).balanceOf(theBorrower);
        (r_.held, r_.moved, r_.fresh) = (o.collateral, collateralAfter, fresh.collateral);
        (r_.paid, r_.received) =
        (FixedPointMathLib.zeroFloorSub(wallet, walletAfter), FixedPointMathLib.zeroFloorSub(walletAfter, wallet));
        _check("after the move at the new penalty");
        r_.ok = true;
    }

    function _movedLoanIsRepriced(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        Shift memory r = _moveAfterAPenaltyChange(s, isToken0, shiftPenaltyBps, shiftAway);
        if (!r.ok) return false;
        uint256 gap = r.moved > r.fresh ? r.moved - r.fresh : r.fresh - r.moved;
        assertLe(
            gap * r.amount,
            (r.fresh / 1e15 + 3) * r.amount + 3 * r.fresh,
            "a moved loan holds what a new loan posts there at the penalty of the moment"
        );
        assertEq(
            r.paid,
            FixedPointMathLib.zeroFloorSub(r.moved, r.held),
            "the borrower adds exactly the collateral the move asks"
        );
        assertEq(
            r.received,
            FixedPointMathLib.zeroFloorSub(r.held, r.moved),
            "the borrower gets back exactly the collateral the move frees"
        );
        console2.log(
            string.concat(
                "REPRICED|",
                _sideName(s, isToken0),
                "|penalty bps now ",
                _n(shiftPenaltyBps),
                shiftAway ? "|moved one tick away" : "|moved one tick closer",
                "|collateral before ",
                _n(r.held),
                "|after ",
                _n(r.moved),
                "|a new loan there posts ",
                _n(r.fresh)
            )
        );
        exercised_ = true;
    }

    function _borrowableFollowsItsThreeSettings(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, false);
        IUniPoolPair[] memory list = _pairList();
        uint16 reserveRatio = _p().getBorrowLimitBps();
        uint16 lendRatio = _p().getLendBorrowBps();
        uint32 lendFactor = _p().getLendFactor(isToken0);
        uint256 reservesPart = _cap(isToken0);
        if (_lendShare(isToken0, 5000) == 0) {
            why = "lend refused";
            return false;
        }
        uint256 whole = _cap(isToken0);
        assertGt(whole, reservesPart, "a lend adds to the borrowable");
        factory.setLendBorrowBps(0, list);
        assertEq(_cap(isToken0), reservesPart, "with the lends' ratio at zero the lends add nothing");
        factory.setLendBorrowBps(lendRatio, list);
        factory.setBorrowLimitBps(0, list);
        assertEq(_cap(isToken0) + reservesPart, whole, "the borrowable is the reserves' part plus the lends' part");
        _assertOnePastTheBorrowableIsRefused(isToken0, _frontier(isToken0) + 3);
        factory.setLendFactor(0, _oneToken(isToken0));
        assertEq(_cap(isToken0), 0, "with the reserves' ratio and the lend factor at zero nothing is borrowable");
        _assertOnePastTheBorrowableIsRefused(isToken0, _frontier(isToken0) + 3);
        factory.setLendFactor(lendFactor / 4, _oneToken(isToken0));
        uint256 counted = _cap(isToken0);
        assertGt(counted, 0, "a smaller lend factor still counts a part of the lends");
        assertLt(counted, whole - reservesPart, "the lends count only up to the reserves times the lend factor");
        factory.setLendFactor(lendFactor, _oneToken(isToken0));
        factory.setBorrowLimitBps(reserveRatio, list);
        assertEq(_cap(isToken0), whole, "the settings put back, the borrowable is back");
        _check("after the settings went round");
        console2.log(
            string.concat(
                "BORROWABLE|",
                _sideName(s, isToken0),
                "|reserves' ratio bps ",
                _n(reserveRatio),
                "|lends' ratio bps ",
                _n(lendRatio),
                "|lend factor bps ",
                _n(lendFactor),
                "|reserves' part ",
                _n(reservesPart),
                "|with the lend ",
                _n(whole),
                "|lend counted at a quarter of the factor ",
                _n(counted)
            )
        );
        exercised_ = true;
    }

    function _ratioCutUnderTheDebt(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 6;
        uint256 amount = _smallAmount(isToken0);
        if (_room(tick, isToken0) < amount || _room(tick - 1, isToken0) < amount || _room(tick + 2, isToken0) < amount)
        {
            why = "no room";
            return false;
        }
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        uint16 reserveRatio = _p().getBorrowLimitBps();
        uint256 borrowedBefore = _borrowed(isToken0);
        uint256 rateBefore = _rate(isToken0);
        factory.setBorrowLimitBps(0, _pairList());
        console2.log(
            string.concat("RATIO-CUT|", _sideName(s, isToken0), "|yearly rate in 1e-9 before, after"),
            rateBefore / 1e18,
            _rate(isToken0) / 1e18
        );
        if (_debt(isToken0) <= _cap(isToken0)) {
            why = "lends keep the borrowed under the borrowable";
            return false;
        }
        assertEq(_borrowed(isToken0), borrowedBefore, "cutting the reserves' ratio closes no loan");
        assertTrue(_active(o.id), "cutting the reserves' ratio liquidates nothing");
        assertEq(_room(tick + 2, isToken0), 0, "nothing more is borrowable once the borrowed is above the borrowable");
        Opened memory fresh = _probe(bob, isToken0, amount, tick + 2);
        assertFalse(fresh.ok, "no new loan passes once the borrowed is above the borrowable");
        assertEq(
            fresh.err, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector, "the refusal names the global limit"
        );
        _assertCloserRefusedAwayAndRepayOpen(o, isToken0, amount, tick);
        factory.setBorrowLimitBps(reserveRatio, _pairList());
        assertGt(_room(tick + 2, isToken0), 0, "the reserves' ratio put back, the tick lends again");
        _check("after the reserves' ratio came back");
        exercised_ = true;
    }

    function _assertCloserRefusedAwayAndRepayOpen(Opened memory o, bool isToken0, uint256 amount, int24 tick) internal {
        uint256 snap = vm.snapshotState();
        (bool closer,, bytes4 err,) = _move(theBorrower, o.id, tick - 1);
        vm.revertToState(snap);
        assertFalse(closer, "an open loan cannot move its liquidation price closer either");
        assertEq(
            err, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector, "the move is refused as a new loan is"
        );
        (bool away,,,) = _move(theBorrower, o.id, tick + 2);
        assertTrue(away, "the open loan can still move its liquidation price away");
        (bool repaid,) = _repay(theBorrower, o.id, amount, false);
        assertTrue(repaid, "the open loan can still be repaid");
    }

    function _levels(bool isToken0, int24 tick) internal view returns (Levels memory l_) {
        l_.cap = _cap(isToken0);
        (l_.onTick, l_.inRange) = _rooms(tick, isToken0);
    }

    function _twoLends(Shape memory s, bool isToken0) internal returns (bool ok_, Levels[3] memory l_) {
        _open(s, false, false);
        (, int24 tick) = UniPoolPairTicks._calcTickRangeBounds(_frontier(isToken0) + 1, grid);
        l_[0] = _levels(isToken0, tick);
        if (_lendShare(isToken0, 4000) == 0) {
            why = "lend refused";
            return (false, l_);
        }
        l_[1] = _levels(isToken0, tick);
        if (_lendShare(isToken0, 5000) == 0) {
            why = "second lend refused";
            return (false, l_);
        }
        l_[2] = _levels(isToken0, tick);
        _check("after the two lends");
        uint256 reserve = _reserve(isToken0);
        console2.log(
            string.concat(
                "LEVELS|",
                _sideName(s, isToken0),
                "|reserves' ratio bps ",
                _n(_p().getBorrowLimitBps()),
                "|global, tick, group in bps of the reserve before ",
                _n(_bps(l_[0].cap, reserve)),
                " ",
                _n(_bps(l_[0].onTick, reserve)),
                " ",
                _n(_bps(l_[0].inRange, reserve)),
                "|after one lend ",
                _n(_bps(l_[1].cap, reserve)),
                " ",
                _n(_bps(l_[1].onTick, reserve)),
                " ",
                _n(_bps(l_[1].inRange, reserve)),
                "|after two lends ",
                _n(_bps(l_[2].cap, reserve)),
                " ",
                _n(_bps(l_[2].onTick, reserve)),
                " ",
                _n(_bps(l_[2].inRange, reserve))
            )
        );
        ok_ = true;
    }

    function _limitsRiseWithTheLends(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        (bool ok, Levels[3] memory l) = _twoLends(s, isToken0);
        if (!ok) return false;
        if (_p().getLendBorrowBps() == 0) {
            assertEq(l[2].cap, l[0].cap, "with the lends' ratio at zero a lend raises no global limit");
            assertEq(l[2].onTick, l[0].onTick, "with the lends' ratio at zero a lend raises no tick's limit");
            assertEq(l[2].inRange, l[0].inRange, "with the lends' ratio at zero a lend raises no group's limit");
            why = "lends' ratio at zero: no limit moves";
            return true;
        }
        assertGt(l[1].cap, l[0].cap, "a lend raises the global limit");
        assertGt(l[2].cap, l[1].cap, "each lend raises the global limit");
        if (_p().getBorrowLimitBps() == 0) {
            why = "reserves' ratio at zero: the tick and the group are left to the gap test";
            return false;
        }
        if (l[1].onTick == 0 || l[1].inRange == 0) {
            why = "no depth on the tick";
            return false;
        }
        _assertRisesWithTheLend(
            l[0].onTick, l[1].onTick, l[1].cap - l[0].cap, l[0].cap, "a lend raises the tick's limit"
        );
        _assertRisesWithTheLend(
            l[1].onTick, l[2].onTick, l[2].cap - l[1].cap, l[0].cap, "each lend raises the tick's limit"
        );
        _assertRisesWithTheLend(
            l[0].inRange, l[1].inRange, l[1].cap - l[0].cap, l[0].cap, "a lend raises the group's limit"
        );
        _assertRisesWithTheLend(
            l[1].inRange, l[2].inRange, l[2].cap - l[1].cap, l[0].cap, "each lend raises the group's limit"
        );
        exercised_ = true;
    }

    function _assertRisesWithTheLend(
        uint256 before,
        uint256 afterTheLend,
        uint256 borrowableAdded,
        uint256 reservesPart,
        string memory what
    ) internal pure {
        assertGe(afterTheLend, before, what);
        if (before * borrowableAdded / reservesPart >= 4) assertGt(afterTheLend, before, what);
    }

    function _oneTickTakes(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, false, false);
        int24 tick = _frontier(isToken0) + 2 + _ticksFor(0.2e18);
        (uint256 onTick, uint256 inRange) = _rooms(tick, isToken0);
        uint256 reserve = _reserve(isToken0);
        uint256 took;
        uint256 loans;
        for (uint256 i; i < 24; ++i) {
            uint256 amount = FixedPointMathLib.min(_room(tick, isToken0), reserve / 16);
            if (amount < _minAmount(isToken0) || !_borrow(theBorrower, isToken0, amount, tick).ok) break;
            took += amount;
            ++loans;
        }
        if (took != 0) _check("after the loans on one tick");
        console2.log(
            string.concat(
                "ONE-TICK|",
                _sideName(s, isToken0),
                "|reserves' ratio bps ",
                _n(_p().getBorrowLimitBps()),
                "|borrowable bps of the reserve ",
                _n(_bps(_cap(isToken0), reserve)),
                "|tick limit bps of the reserve ",
                _n(_bps(onTick, reserve)),
                "|group limit ",
                _n(_bps(inRange, reserve)),
                "|one tick took bps of the reserve ",
                _n(_bps(took, reserve)),
                "|in loans ",
                _n(loans)
            )
        );
        exercised_ = true;
    }

    function _bufferRaisedAfterTheOpening(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 base = _frontier(isToken0);
        int24 raise = _ticksFor(raiseWad) + 3;
        uint256 amount = _smallAmount(isToken0);
        if (
            _room(base + 2, isToken0) < amount || _room(base + 3, isToken0) < amount
                || _room(base + raise + 6, isToken0) < amount || _room(base + raise + 2, isToken0) < amount
        ) {
            why = "no room";
            return false;
        }
        Opened memory near = _borrow(theBorrower, isToken0, amount, base + 2);
        Opened memory far = _borrow(theBorrower, isToken0, amount, base + raise + 6);
        if (!near.ok || !far.ok) {
            why = "loan refused";
            return false;
        }
        if (!_setBuffer(_p().getTickBuffer() + int16(raise))) {
            why = "buffer refused";
            return false;
        }
        assertEq(_frontier(isToken0), base + raise, "the gap is wider by what the factory added");
        assertEq(_room(base + 2, isToken0), 0, "nothing more is borrowable at the open loan's liquidation price");
        Opened memory fresh = _probe(bob, isToken0, amount, base + 2);
        assertFalse(fresh.ok, "a new loan is refused where the open loan sits");
        assertEq(fresh.err, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "the refusal names the tick");
        pair.liquidate();
        assertTrue(_active(near.id), "widening the gap liquidates nothing");
        _assertMoveIntoTheGapRefused(far.id, isToken0, amount, base + 3);
        (bool up, uint128 collateralUp,,) = _move(theBorrower, near.id, base + 3);
        assertTrue(up, "a loan the wider gap covers can still move its liquidation price away, inside the gap");
        assertGt(collateralUp, near.collateral, "moving away adds collateral");
        (bool out,,,) = _move(theBorrower, near.id, base + raise + 2);
        assertTrue(out, "a loan the wider gap covers can move out of the gap");
        (bool repaid,) = _repay(theBorrower, near.id, amount, false);
        assertTrue(repaid, "a loan can always be repaid whatever the gap");
        _check("after the gap widened");
        exercised_ = true;
    }

    function _assertMoveIntoTheGapRefused(LoanId id, bool isToken0, uint256 amount, int24 tick) internal {
        uint256 snap = vm.snapshotState();
        (bool inside,, bytes4 err, bytes memory ret) = _move(theBorrower, id, tick);
        vm.revertToState(snap);
        Opened memory fresh = _probe(bob, isToken0, amount, tick);
        assertFalse(inside, "a loan cannot move its liquidation price into the wider gap");
        assertEq(err, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "the refusal names the tick");
        assertEq(keccak256(ret), keccak256(fresh.ret), "the move is refused exactly as a new loan is");
    }

    function _bufferFloorFollowsItsCouplings(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        IUniPoolPair[] memory list = _pairList();
        if (
            !_setPenaltyAndFees(
                    _kFees(
                        DefaultPairConfig.LIQUIDATION_PENALTY_BPS,
                        DefaultPairConfig.LP_SWAP_FEE_PIPS,
                        DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS
                    )
                ) || !_setBand(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, DefaultPairConfig.PRICE_DECAY)
        ) {
            why = "production guard refused";
            return false;
        }
        uint256 need = _minBufferAt(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, DefaultPairConfig.PRICE_DECAY);
        if (need == 0 || 4 * need + 4 > uint256(uint16(type(int16).max))) {
            why = "floor out of the test's reach";
            return false;
        }
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setTickBuffer(int16(uint16(need - 1)), list);
        factory.setTickBuffer(int16(uint16(need)), list);
        (,, uint24 burn) = _p().getFeesPips();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setFees(140_000, DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS, burn, 0, 0, 0, 0, list);
        factory.setTickBuffer(int16(uint16(4 * need + 4)), list);
        factory.setFees(140_000, DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS, burn, 0, 0, 0, 0, list);
        uint256 needAtTheHigherFee =
            _minBufferAt(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, DefaultPairConfig.PRICE_DECAY);
        assertGt(needAtTheHigherFee, need, "a higher swap fee asks for a wider gap");
        uint256 needAtTheLongerDelay = _assertTheCorrectionDelayOnlyBindsTheNextSetting(list, needAtTheHigherFee);
        Opened memory o = _probe(
            theBorrower,
            isToken0,
            FixedPointMathLib.min(_smallAmount(isToken0), _room(_frontier(isToken0) + 1, isToken0)),
            _frontier(isToken0) + 1
        );
        assertTrue(o.ok || !_isLimitRefusal(o.err), "the first tick past the gap is open");
        console2.log(
            string.concat(
                "BUFFER-FLOOR|",
                _sideName(s, isToken0),
                "|ticks at the 5% fee ",
                _n(need),
                "|at the 14.75% fee ",
                _n(needAtTheHigherFee),
                "|with the correction delay at one hour ",
                _n(needAtTheLongerDelay)
            )
        );
        exercised_ = true;
    }

    function _assertTheCorrectionDelayOnlyBindsTheNextSetting(IUniPoolPair[] memory list, uint256 needBefore)
        internal
        returns (uint256 needAfter_)
    {
        uint64 delay = factory.getCorrectionDelay();
        int16 buffer = _p().getTickBuffer();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidCorrectionDelay.selector);
        factory.setCorrectionDelay(FactoryConstants.MIN_CORRECTION_DELAY - 1);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidCorrectionDelay.selector);
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY + 1);
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY);
        needAfter_ = _minBufferAt(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, DefaultPairConfig.PRICE_DECAY);
        assertGt(needAfter_, needBefore, "a longer correction delay asks for a wider gap");
        assertEq(_p().getTickBuffer(), buffer, "a new correction delay changes no pair's gap by itself");
        if (uint256(int256(buffer)) < needAfter_) {
            vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
            factory.setTickBuffer(buffer, list);
        }
        factory.setCorrectionDelay(delay);
        factory.setTickBuffer(buffer, list);
    }

    function _minimumRaisedAfterTheOpening(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 6;
        uint256 amount = _smallAmount(isToken0);
        if (_room(tick, isToken0) < amount || _room(tick - 1, isToken0) < amount || _room(tick + 1, isToken0) < amount)
        {
            why = "no room";
            return false;
        }
        Opened memory under = _probe(bob, isToken0, _minAmount(isToken0) - 1, tick);
        assertFalse(under.ok, "a loan under the minimum is refused");
        assertEq(under.err, IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector, "the refusal names the minimum");
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        uint256 raised = raisedMinimum == 0 ? 2 * amount : raisedMinimum;
        try factory.setMinTokenAmount(isToken0, uint128(raised), _pairList()) { }
        catch {
            knobsRefused = true;
            why = "minimum refused by the factory";
            return false;
        }
        assertEq(_minAmount(isToken0), raised, "the pair holds the minimum the factory set");
        _assertCloserFollowsTheMinimum(o, isToken0, amount, tick, amount < raised);
        (bool away,,,) = _move(theBorrower, o.id, tick + 1);
        assertTrue(away, "whatever the minimum, an open loan can move its liquidation price away");
        (bool repaid,) = _repay(theBorrower, o.id, amount, false);
        assertTrue(repaid, "whatever the minimum, an open loan can be repaid");
        _check("after the repay under the new minimum");
        exercised_ = true;
    }

    function _assertCloserFollowsTheMinimum(Opened memory o, bool isToken0, uint256 amount, int24 tick, bool under)
        internal
    {
        Opened memory fresh = _probe(bob, isToken0, amount, tick - 1);
        uint256 snap = vm.snapshotState();
        (bool closer,, bytes4 err,) = _move(theBorrower, o.id, tick - 1);
        vm.revertToState(snap);
        bytes4 belowMinimum = IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector;
        if (under) {
            assertFalse(fresh.ok, "a new loan under the new minimum is refused");
            assertEq(fresh.err, belowMinimum, "the refusal names the minimum");
            assertFalse(closer, "an open loan under the new minimum cannot move its liquidation price closer");
            assertEq(err, belowMinimum, "the move is refused as a new loan is");
        } else {
            assertTrue(fresh.err != belowMinimum, "a loan at or above the minimum is not refused for it");
            assertTrue(err != belowMinimum, "a move of a loan at or above the minimum is not refused for it");
        }
    }

    function _lentCollateralRepayIsNeverBlocked(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        (bool ok, Opened memory mine,,) = _openLentPair(s, isToken0);
        if (!ok) return false;
        bool cSide = !isToken0;
        _ladder(carol, cSide, _cap(cSide), 8, 90);
        _applyKnobs(lateKnobs);
        LoanInfo memory loan = _loan(mine.id);
        uint256 wallet = _collat(isToken0).balanceOf(theBorrower);
        (bool repaid,) = _repay(theBorrower, mine.id, loan.amount, false);
        assertTrue(repaid, "a borrower whose collateral is lent can always repay");
        uint256 got = _collat(isToken0).balanceOf(theBorrower) - wallet;
        (, uint128 shares, uint256 value) = _p().getSupplyPosition(theBorrower, cSide);
        if (shares == 0) {
            assertGe(got + 1, mine.collateral, "with no share handed over, the collateral comes back whole in tokens");
            why = "paid in tokens";
        } else {
            assertEq(got, 0, "the collateral never comes back as a mix of tokens and shares");
            assertGe(value + loan.collateralWedge + 2, mine.collateral, "the shares are worth the collateral");
            why = "paid in shares";
        }
        _check("after the repay of a lent collateral");
        exercised_ = true;
    }

    function _lendingTheCollateralFollowsTheLendBudget(Shape memory s, bool isToken0)
        internal
        returns (bool exercised_)
    {
        _open(s, true, true);
        int24 tick = _frontier(isToken0) + 6;
        uint256 amount = FixedPointMathLib.min(50 * _smallAmount(isToken0), _room(tick, isToken0) / 3);
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        assertFalse(_loan(o.id).isLent, "a collateral is not lent at the opening");
        _nextBlock(12);
        uint256 budget = _p().getMaxLendAssets(!isToken0);
        (bool lent,) = _lendCollateral(theBorrower, o.id);
        if (uint256(o.collateral) + 2 <= budget) {
            assertTrue(lent, "a collateral that fits the lend budget can be lent after the opening");
        }
        if (budget == 0) assertFalse(lent, "with no lend budget left a collateral cannot be lent");
        assertEq(_loan(o.id).isLent, lent, "the loan says whether its collateral is lent");
        _check("after the collateral was offered to the lends");
        why = lent ? "collateral lent" : "collateral refused by the lend budget";
        exercised_ = true;
    }

    function _borrowedBetween(bool isToken0, int24 from, int24 to) internal view returns (uint256 borrowed_) {
        for (int24 t = from; t < to; ++t) {
            uint232 version = _p().getTickVersion(t, isToken0);
            TickData memory data = isToken0 ? _p().getTickData0(t, version) : _p().getTickData1(t, version);
            borrowed_ += data.amount;
        }
    }

    function _takeEveryTicksRoom(bool isToken0, int24 from, int24 to)
        internal
        returns (uint256 taken_, uint256 loans_)
    {
        uint256 minAmount = _minAmount(isToken0);
        for (int24 t = from; t < to; ++t) {
            for (uint256 tries; tries < 6; ++tries) {
                uint256 room = _room(t, isToken0);
                if (room < minAmount || !_borrow(carol, isToken0, room, t).ok) break;
                taken_ += room;
                ++loans_;
            }
        }
    }

    function _readTheGroupFromEachTick(bool isToken0, GroupFill memory g) internal view {
        g.lowestReading = type(uint256).max;
        for (int24 t = g.first; t < g.next; ++t) {
            (, uint256 reading) = _rooms(t, isToken0);
            if (reading == 0) {
                ++g.blindTicks;
                continue;
            }
            if (reading < g.lowestReading) g.lowestReading = reading;
            if (reading > g.highestReading) g.highestReading = reading;
        }
    }

    function _probeTheFilledGroup(bool isToken0, GroupFill memory g) internal {
        uint256 minAmount = _minAmount(isToken0);
        for (int24 t = g.first; t < g.next; ++t) {
            (, uint256 left) = _rooms(t, isToken0);
            if (left > g.mostLeftOnATick) g.mostLeftOnATick = left;
            Opened memory probe = _probe(bob, isToken0, minAmount, t);
            if (probe.ok || !_isLimitRefusal(probe.err)) {
                if (g.probesPastTheLimits == 0) (g.probeTick, g.probeErr) = (t, probe.err);
                ++g.probesPastTheLimits;
            }
        }
    }

    function _groupFilledFromEveryTick(Shape memory s, bool isToken0) internal returns (GroupFill memory g_) {
        _open(s, false, false);
        (, g_.first) = UniPoolPairTicks._calcTickRangeBounds(_frontier(isToken0) + 1, grid);
        (, g_.next) = UniPoolPairTicks._calcTickRangeBounds(g_.first, grid);
        uint256 minAmount = _minAmount(isToken0);
        _readTheGroupFromEachTick(isToken0, g_);
        if (g_.highestReading < 4 * minAmount) {
            why = "limits under the minimum loan";
            return g_;
        }
        if (g_.highestReading + 2 * minAmount > _headroom(isToken0)) {
            why = "the global limit binds first";
            return g_;
        }
        uint256 x = _room(g_.first, isToken0);
        if (x < minAmount || !_borrow(theBorrower, isToken0, x, g_.first).ok) {
            why = "first loan refused";
            return g_;
        }
        _fillTheGroup(isToken0, g_.first + 1, g_.next);
        g_.borrowed = _borrowedBetween(isToken0, g_.first, g_.next);
        (, g_.leftAtTheLastTick) = _rooms(g_.next - 1, isToken0);
        _probeTheFilledGroup(isToken0, g_);
        (g_.pushed, g_.pushLoans) = _takeEveryTicksRoom(isToken0, g_.first, g_.next);
        (g_.pushedAgain,) = _takeEveryTicksRoom(isToken0, g_.first, g_.next);
        g_.borrowedInTheEnd = _borrowedBetween(isToken0, g_.first, g_.next);
        _check("after the group was filled from every tick");
        g_.ok = true;
    }

    function _logGroupFill(Shape memory s, bool isToken0, GroupFill memory g) internal view {
        (uint64 lnBase,,,) = _p().getTickGrid();
        uint256 spread = g.highestReading - g.lowestReading;
        uint256 width = uint256(int256(g.next - g.first)) * lnBase;
        console2.log(
            string.concat(
                "GROUP-SPREAD|",
                _sideName(s, isToken0),
                "|ticks, step in 1e-18 ",
                _n(uint256(int256(g.next - g.first))),
                " ",
                _n(lnBase),
                "|spread in 1e-12 of the lowest reading ",
                _n(spread * 1e12 / g.lowestReading),
                "|spread times the group's width in 1e-21 of the lowest ",
                _n(spread * width * 1e3 / g.lowestReading)
            )
        );
        console2.log(
            string.concat(
                "GROUP-READINGS|",
                _sideName(s, isToken0),
                "|ticks in the group ",
                _n(uint256(int256(g.next - g.first))),
                "|ticks reading zero ",
                _n(g.blindTicks),
                "|lowest reading of the group limit ",
                _n(g.lowestReading),
                "|highest reading ",
                _n(g.highestReading),
                "|spread in 1e-12 of the limit ",
                _n((g.highestReading - g.lowestReading) * 1e12 / g.highestReading)
            )
        );
        console2.log(
            string.concat(
                "GROUP-FILLED|",
                _sideName(s, isToken0),
                "|minimum loan ",
                _n(_minAmount(isToken0)),
                "|borrowed in the group after the fill ",
                _n(g.borrowed),
                "|left as read from the last tick ",
                _n(g.leftAtTheLastTick),
                "|most left as read from any tick ",
                _n(g.mostLeftOnATick),
                "|ticks where a minimum loan passes the limits ",
                _n(g.probesPastTheLimits),
                "|first such tick's answer ",
                vm.toString(abi.encodePacked(g.probeErr))
            )
        );
        console2.log(
            string.concat(
                "GROUP-PUSHED|",
                _sideName(s, isToken0),
                "|borrowed further by taking every tick's room ",
                _n(g.pushed),
                "|in loans ",
                _n(g.pushLoans),
                "|borrowed further on a second pass ",
                _n(g.pushedAgain),
                "|borrowed in the end ",
                _n(g.borrowedInTheEnd),
                "|above the lowest reading by ",
                _n(FixedPointMathLib.zeroFloorSub(g.borrowedInTheEnd, g.lowestReading)),
                "|under the highest reading by ",
                _n(FixedPointMathLib.zeroFloorSub(g.highestReading, g.borrowedInTheEnd))
            )
        );
    }

    function _groupNeverAboveItsHighestReading(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        GroupFill memory g = _groupFilledFromEveryTick(s, isToken0);
        if (!g.ok) return false;
        _logGroupFill(s, isToken0, g);
        uint256 spread = (g.highestReading - g.lowestReading) * 1e12 / g.lowestReading;
        if (spread > worstGroupSpread) worstGroupSpread = spread;
        {
            (uint64 lnBase,,,) = _p().getTickGrid();
            uint256 width = uint256(int256(g.next - g.first)) * lnBase;
            uint256 spreadOverTheGroup = (g.highestReading - g.lowestReading) * width * 1e3 / g.lowestReading;
            if (spreadOverTheGroup > worstGroupSpreadOverItsWidth) worstGroupSpreadOverItsWidth = spreadOverTheGroup;
            assertLe(
                (g.highestReading - g.lowestReading) * width,
                g.lowestReading * 4e12,
                "the readings of one group differ by less than the margin the model keeps, 2 millionths of price per edge"
            );
        }
        assertLe(
            g.borrowedInTheEnd,
            g.highestReading,
            "a group never holds more than the largest reading of its limit among its ticks"
        );
        exercised_ = true;
    }

    function _toleranceShape() internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 100, curve: 7, fee: STATIC_FEE, decimals0: 18, decimals1: 6 });
    }

    function _splitAtTheSettings(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, splitRaised, false);
        Split memory r = _splitAgainstOneSwap(isToken0, 40);
        _logSplit(splitTag, s, isToken0, r);
        exercised_ = r.loans >= 2;
        if (!exercised_) why = "fewer than two loans";
    }

    function _shiftOnEverySide(uint16 newPenalty, bool away) internal returns (Shift[] memory shifts_) {
        knobs = _kFees(
            DefaultPairConfig.LIQUIDATION_PENALTY_BPS,
            DefaultPairConfig.LP_SWAP_FEE_PIPS,
            DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS
        );
        shifts_ = new Shift[](2 * CURVES);
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                shifts_[2 * i + d] = _moveAfterAPenaltyChange(_loopShape(i), d == 0, newPenalty, away);
                vm.revertToState(root);
                if (shifts_[2 * i + d].ok) _logShift(_loopShape(i), d == 0, shifts_[2 * i + d], away);
            }
        }
    }

    function _logShift(Shape memory s, bool isToken0, Shift memory r, bool away) internal view {
        string memory line =
            string.concat("PENALTY-MOVED|", _sideName(s, isToken0), away ? "|one tick away" : "|one tick closer");
        line = _two(string.concat(line, "|collateral held, after the move "), r.held, r.moved);
        console2.log(_two(string.concat(line, "|added, handed back "), r.paid, r.received));
    }

    function _shiftBps(Shift memory r) internal pure returns (uint256 bps_) {
        bps_ = (r.paid + r.received) * 10_000 / r.held;
    }

    function _reservesPart(bool isToken0) internal returns (uint256 part_) {
        IUniPoolPair[] memory list = _pairList();
        uint16 lendRatio = _p().getLendBorrowBps();
        factory.setLendBorrowBps(0, list);
        part_ = _cap(isToken0);
        factory.setLendBorrowBps(lendRatio, list);
    }

    function _twoLendsAtTheReservesRatioZero(Shape memory s, bool isToken0) internal returns (ZeroRatio memory z_) {
        (bool ok, Levels[3] memory l) = _twoLends(s, isToken0);
        if (!ok) return z_;
        (z_.before, z_.oneLend, z_.twoLends) = (l[0], l[1], l[2]);
        z_.reserve = _reserve(isToken0);
        (, int24 tick) = UniPoolPairTicks._calcTickRangeBounds(_frontier(isToken0) + 1, grid);
        IUniPoolPair[] memory list = _pairList();
        factory.setLendBorrowBps(0, list);
        factory.setBorrowLimitBps(DefaultPairConfig.BORROW_LIMIT_BPS, list);
        z_.plain = _levels(isToken0, tick);
        z_.ok = true;
    }

    function _assertTimesItsSetting(
        uint256 limit,
        uint256 depth,
        uint256 settingBps,
        uint256 headroom,
        string memory what
    ) internal pure {
        if (limit < headroom) {
            assertLe(
                limit * BPS, depth * settingBps, string.concat(what, " is never above the depth times its setting")
            );
            assertLt(
                depth * settingBps - limit * BPS,
                BPS,
                string.concat(what, " is the depth times its setting, rounded down")
            );
        } else {
            assertEq(limit, headroom, string.concat(what, " never reads above the borrowable left"));
            assertGe(depth * settingBps, headroom * BPS, string.concat(what, " is cut by the global limit only"));
        }
    }

    function _assertTimesTheLends(
        uint256 plain,
        uint256 scaled,
        uint256 reservesPart,
        uint256 borrowable,
        string memory what
    ) internal pure {
        if (scaled < borrowable) {
            assertLe(
                scaled * reservesPart,
                plain * borrowable,
                string.concat(what, " is never above its plain limit times the borrowable over the reserves' part")
            );
            assertLt(
                plain * borrowable - scaled * reservesPart,
                reservesPart,
                string.concat(what, " is its plain limit times the borrowable over the reserves' part, rounded down")
            );
        } else {
            assertEq(scaled, borrowable, string.concat(what, " never reads above the borrowable"));
            assertGe(
                plain * borrowable, borrowable * reservesPart, string.concat(what, " is cut by the global limit only")
            );
        }
    }

    function _readDepthAndLimits(bool isToken0, LimitRun memory r) internal {
        IUniPoolPair[] memory list = _pairList();
        (r.tickBps, r.rangeBps) = _p().getMaxBorrowPerTickAndRange();
        r.set = _levels(isToken0, r.tick);
        factory.setMaxBorrowPerTickAndRange(uint32(BPS), uint32(BPS), list);
        r.depth = _levels(isToken0, r.tick);
        factory.setMaxBorrowPerTickAndRange(
            FactoryConstants.MAX_BORROW_PER_TICK_BPS, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS, list
        );
        Levels memory most = _levels(isToken0, r.tick);
        factory.setMaxBorrowPerTickAndRange(r.tickBps, r.rangeBps, list);
        if (r.depth.onTick < r.depth.cap) {
            _assertTimesItsSetting(r.set.onTick, r.depth.onTick, r.tickBps, r.set.cap, "the tick's limit");
            _assertTimesItsSetting(
                most.onTick,
                r.depth.onTick,
                FactoryConstants.MAX_BORROW_PER_TICK_BPS,
                most.cap,
                "the tick's largest limit"
            );
        }
        if (r.depth.inRange < r.depth.cap) {
            _assertTimesItsSetting(r.set.inRange, r.depth.inRange, r.rangeBps, r.set.cap, "the group's limit");
            _assertTimesItsSetting(
                most.inRange,
                r.depth.inRange,
                FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS,
                most.cap,
                "the group's largest limit"
            );
        }
    }

    function _assertLendsMultiplyTheLimits(bool isToken0, LimitRun memory r, string memory when) internal view {
        Levels memory now_ = _levels(isToken0, r.tick);
        if (r.set.onTick < r.set.cap) {
            _assertTimesTheLends(
                r.set.onTick, now_.onTick, r.reservesPart, now_.cap, string.concat("the tick's limit ", when)
            );
        }
        if (r.set.inRange < r.set.cap) {
            _assertTimesTheLends(
                r.set.inRange, now_.inRange, r.reservesPart, now_.cap, string.concat("the group's limit ", when)
            );
        }
    }

    function _lendsMultiplyTheLimits(bool isToken0, LimitRun memory r) internal returns (bool lent_) {
        lent_ = _lendShare(isToken0, limitLendShareBps) != 0;
        r.lent = _levels(isToken0, r.tick);
        r.reservesPart = _reservesPart(isToken0);
        assertEq(r.reservesPart, r.set.cap, "a lend leaves the reserves' part of the borrowable as it was");
        assertGe(r.lent.cap, r.set.cap, "a lend never lowers the borrowable");
        _assertLendsMultiplyTheLimits(isToken0, r, "after the lend");
        if (!lent_) {
            assertEq(r.lent.onTick, r.set.onTick, "with no lend the tick's limit stays as it was");
            assertEq(r.lent.inRange, r.set.inRange, "with no lend the group's limit stays as it was");
            return false;
        }
        IUniPoolPair[] memory list = _pairList();
        uint16 lendRatio = _p().getLendBorrowBps();
        uint32 lendFactor = _p().getLendFactor(isToken0);
        factory.setLendFactor(lendFactor / 4, _oneToken(isToken0));
        _assertLendsMultiplyTheLimits(isToken0, r, "with the lend factor cut to a quarter");
        factory.setLendFactor(lendFactor, _oneToken(isToken0));
        factory.setLendBorrowBps(lendRatio / 2, list);
        _assertLendsMultiplyTheLimits(isToken0, r, "with the lends' ratio cut by half");
        factory.setLendBorrowBps(0, list);
        Levels memory none = _levels(isToken0, r.tick);
        assertEq(none.onTick, r.set.onTick, "with the lends' ratio at zero the tick's limit is the plain one");
        assertEq(none.inRange, r.set.inRange, "with the lends' ratio at zero the group's limit is the plain one");
        factory.setLendBorrowBps(lendRatio, list);
    }

    function _two(string memory head, uint256 x, uint256 y) internal view returns (string memory text_) {
        text_ = string.concat(head, _n(x), " ", _n(y));
    }

    function _logLimitRun(Shape memory s, bool isToken0, LimitRun memory r) internal view {
        uint256 reserve = _reserve(isToken0);
        string memory line = string.concat("LIMITS-COMPUTED|", _sideName(s, isToken0));
        line = _two(string.concat(line, "|limits bps "), r.tickBps, r.rangeBps);
        line = _two(
            string.concat(line, "|in 1e-6 of the reserve: depth of the tick, of the group "),
            r.depth.onTick * 1e6 / reserve,
            r.depth.inRange * 1e6 / reserve
        );
        line = _two(
            string.concat(line, "|tick limit, group limit "),
            r.set.onTick * 1e6 / reserve,
            r.set.inRange * 1e6 / reserve
        );
        line = _two(
            string.concat(line, "|reserves' part, borrowable with the lend "),
            r.reservesPart * 1e6 / reserve,
            r.lent.cap * 1e6 / reserve
        );
        console2.log(
            _two(
                string.concat(line, "|tick limit, group limit with the lend "),
                r.lent.onTick * 1e6 / reserve,
                r.lent.inRange * 1e6 / reserve
            )
        );
    }

    function _limitsFollowTheirSettings(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, false, false);
        LimitRun memory r;
        r.tick = _frontier(isToken0) + 2 + _ticksFor(limitTickWad);
        _readDepthAndLimits(isToken0, r);
        if (r.set.cap == 0) {
            assertEq(r.set.onTick, 0, "with nothing borrowable the tick reads no room");
            assertEq(r.set.inRange, 0, "with nothing borrowable the group reads no room");
            why = "reserves' ratio at zero: nothing borrowable before a lend, left to its own test";
            return true;
        }
        if (r.depth.onTick == 0 && r.depth.inRange == 0) {
            why = "no depth on the tick";
            return false;
        }
        bool lent = _lendsMultiplyTheLimits(isToken0, r);
        _check("after the limits were read");
        _logLimitRun(s, isToken0, r);
        if (!lent) why = "ran with no lend possible";
        exercised_ = true;
    }

    function _exampleRead(Example memory e, uint256 step, bool isToken0, int24 tick) internal view {
        uint256 reserve = _reserve(isToken0);
        Levels memory l = _levels(isToken0, tick);
        (e.tick[step], e.group[step], e.borrowable[step]) =
        (l.onTick * 100_000 / reserve, l.inRange * 100_000 / reserve, l.cap * 100_000 / reserve);
    }

    function _ownersExample(bool isToken0) internal returns (Example memory e_) {
        Shape memory s = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
        _open(s, false, false);
        IUniPoolPair[] memory list = _pairList();
        int24 tick = _frontier(isToken0) + 2 + _ticksFor(0.2e18);
        _exampleRead(e_, 0, isToken0, tick);
        assertGt(_lendShare(isToken0, 10_000), 0, "the whole lend budget is lent");
        _exampleRead(e_, 1, isToken0, tick);
        factory.setBorrowLimitBps(1000, list);
        _exampleRead(e_, 2, isToken0, tick);
        factory.setBorrowLimitBps(100, list);
        _exampleRead(e_, 3, isToken0, tick);
        factory.setBorrowLimitBps(1000, list);
        factory.setLendBorrowBps(4500, list);
        _exampleRead(e_, 4, isToken0, tick);
        factory.setLendBorrowBps(9000, list);
        factory.setLendFactor(5000, _oneToken(isToken0));
        _exampleRead(e_, 5, isToken0, tick);
        _check("after the example");
        string memory name = string.concat("EXAMPLE|", _sideName(s, isToken0));
        console2.log(_six(string.concat(name, "|tick limit in 1e-5 of the reserve at the six steps: "), e_.tick));
        console2.log(_six(string.concat(name, "|group limit: "), e_.group));
        console2.log(_six(string.concat(name, "|borrowable: "), e_.borrowable));
    }

    function _six(string memory head, uint256[6] memory v) internal view returns (string memory text_) {
        text_ = head;
        for (uint256 i; i < 6; ++i) {
            text_ = string.concat(text_, i == 0 ? "" : " ", _n(v[i]));
        }
    }

    function _rateCurve(bool isToken0) internal view returns (RateCurve memory c_) {
        (InterestParams memory p0, InterestParams memory p1) = _p().getInterestParams();
        InterestParams memory p = isToken0 ? p0 : p1;
        uint256 bpsInRay = RAY / BPS;
        c_.base = p.interestRateBaseBps * bpsInRay;
        c_.optimal = c_.base + p.interestRateOptimalBps * bpsInRay;
        c_.top = c_.optimal + p.interestRateAddBps * bpsInRay;
        c_.ceiling = FactoryConstants.MAX_INTEREST_RATE_BPS * bpsInRay;
        c_.optimalPointBps = p.optimalPointBps;
    }

    function _rateRead(bool isToken0) internal view returns (RateRead memory r_) {
        (r_.debt, r_.cap, r_.rate) = (_debt(isToken0), _cap(isToken0), _rate(isToken0));
    }

    function _assertRateOnItsCurve(RateRead memory r, RateCurve memory c) internal pure {
        if (r.cap == 0) {
            assertEq(r.rate, c.ceiling, "with nothing borrowable the rate reads its ceiling");
            return;
        }
        assertGe(r.rate, c.base, "the rate is never under the base rate");
        assertLe(r.rate, c.ceiling, "the rate is never above its ceiling");
        if (r.debt == 0) assertEq(r.rate, c.base, "with nothing borrowed the rate is the base rate");
        if (BPS * r.debt <= r.cap * c.optimalPointBps) {
            assertLe(r.rate, c.optimal, "up to the optimal utilisation the rate is at most the optimal rate");
        } else {
            assertGe(r.rate, c.optimal, "past the optimal utilisation the rate is at least the optimal rate");
        }
        if (r.debt <= r.cap) {
            assertLe(r.rate, c.top, "borrowed within the borrowable, the rate is within the curve's top");
        }
        if (r.debt >= r.cap) {
            assertGe(r.rate, c.top, "borrowed at or past the borrowable, the rate is at the top or over");
        }
    }

    function _assertRateFollowsTheUtilisation(RateRead memory a, RateRead memory b) internal pure {
        if (a.cap == 0 || b.cap == 0) return;
        if (a.debt * b.cap == b.debt * a.cap) {
            assertEq(a.rate, b.rate, "the same borrowed over borrowable reads the same rate");
        } else if (a.debt * b.cap < b.debt * a.cap) {
            assertLe(a.rate, b.rate, "more borrowed over borrowable never reads a lower rate");
        } else {
            assertGe(a.rate, b.rate, "less borrowed over borrowable never reads a higher rate");
        }
    }

    function _noteRead(
        Climb memory m,
        RateRead memory r,
        RateRead memory last,
        RateCurve memory c,
        uint256 reservesPart
    ) internal pure {
        _assertRateOnItsCurve(r, c);
        _assertRateFollowsTheUtilisation(last, r);
        ++m.reads;
        if (r.debt > reservesPart && r.debt <= r.cap) ++m.readsPastTheReservesPart;
        if (r.debt != 0 && r.debt + 1 >= r.cap / 2 && r.debt <= r.cap / 2) m.rateAtHalf = r.rate;
        if (r.debt == r.cap) (m.reachedTheTop, m.rateAtTheTop) = (true, r.rate);
        (last.debt, last.cap, last.rate) = (r.debt, r.cap, r.rate);
    }

    function _borrowToward(bool isToken0, uint256 goal, int24 tick) internal returns (bool reached_) {
        uint256 debt = _debt(isToken0);
        if (debt >= goal) return true;
        uint256 minAmount = _minAmount(isToken0);
        uint256 amount = FixedPointMathLib.min(_room(tick, isToken0), FixedPointMathLib.max(goal - debt, minAmount));
        if (amount < minAmount || !_borrow(carol, isToken0, amount, tick).ok) return false;
        reached_ = _debt(isToken0) >= goal;
    }

    function _climbTheRate(bool isToken0, RateCurve memory c, RateRead memory last, uint256 reservesPart)
        internal
        returns (Climb memory m_)
    {
        uint16[7] memory targets = [uint16(500), 2500, 5000, 7500, 9000, 9900, 10_000];
        int24 base = _frontier(isToken0);
        uint256 t;
        for (uint256 k = 1; k <= 240 && t < targets.length; ++k) {
            if (!_borrowToward(isToken0, last.cap * targets[t] / BPS, base + int24(int256(k)))) continue;
            _noteRead(m_, _rateRead(isToken0), last, c, reservesPart);
            ++t;
        }
    }

    function _climbedRate(Shape memory s, bool isToken0) internal returns (bool ran_, Climb memory m_) {
        _open(s, true, false);
        RateCurve memory c = _rateCurve(isToken0);
        RateRead memory last = _rateRead(isToken0);
        _assertRateOnItsCurve(last, c);
        if (last.cap == 0) {
            why = "nothing borrowable: the rate reads its ceiling";
            return (true, m_);
        }
        uint256 reservesPart = _reservesPart(isToken0);
        m_ = _climbTheRate(isToken0, c, last, reservesPart);
        m_.borrowableBpsOfTheReserve = _bps(last.cap, _reserve(isToken0));
        if (m_.reachedTheTop) {
            assertEq(m_.rateAtTheTop, c.top, "with the whole borrowable borrowed the rate is the top");
        }
        _check("after the climb");
        if (last.debt != 0) _assertRatePastTheBorrowable(isToken0, c, last);
        _logRate(s, isToken0, m_, last, reservesPart);
        ran_ = m_.reads >= 2;
        if (!ran_) why = "fewer than two readings";
    }

    function _rateFollowsBorrowedOverBorrowable(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        (exercised_,) = _climbedRate(s, isToken0);
    }

    function _logRate(Shape memory s, bool isToken0, Climb memory m, RateRead memory last, uint256 reservesPart)
        internal
        view
    {
        string memory line = string.concat("RATE|", _sideName(s, isToken0));
        line = _two(
            string.concat(line, "|reserves' part in bps of the borrowable, borrowed in bps of the borrowable "),
            _bps(reservesPart, last.cap),
            _bps(last.debt, last.cap)
        );
        line = _two(
            string.concat(line, "|readings, of which with more borrowed than the reserves' part "),
            m.reads,
            m.readsPastTheReservesPart
        );
        line = string.concat(line, m.reachedTheTop ? "|whole borrowable borrowed" : "|borrowable not reached");
        console2.log(
            _two(
                string.concat(line, "|yearly rate in bps: at the last reading, with half borrowed "),
                last.rate * BPS / RAY,
                m.rateAtHalf * BPS / RAY
            )
        );
    }

    function _assertRatePastTheBorrowable(bool isToken0, RateCurve memory c, RateRead memory last) internal {
        IUniPoolPair[] memory list = _pairList();
        uint16 reserveRatio = _p().getBorrowLimitBps();
        uint16 lendRatio = _p().getLendBorrowBps();
        RateRead memory before = _rateRead(isToken0);
        _assertRateOnItsCurve(before, c);
        _assertRateFollowsTheUtilisation(last, before);
        factory.setBorrowLimitBps(reserveRatio / 3, list);
        factory.setLendBorrowBps(lendRatio / 3, list);
        RateRead memory cut = _rateRead(isToken0);
        _assertRateOnItsCurve(cut, c);
        _assertRateFollowsTheUtilisation(before, cut);
        factory.setLendBorrowBps(lendRatio, list);
        factory.setBorrowLimitBps(reserveRatio, list);
        RateRead memory back = _rateRead(isToken0);
        assertEq(back.rate, before.rate, "the ratios put back, the rate is back");
        assertEq(back.cap, before.cap, "the ratios put back, the borrowable is back");
    }

    function _lendTheReserve(bool isToken0) internal returns (bool lent_) {
        if (_p().getLendFactor(isToken0) < 2 * BPS) factory.setLendFactor(uint32(2 * BPS), _oneToken(isToken0));
        uint256 reserve = _reserve(isToken0);
        vm.prank(theLender);
        try pair.lendAssets(isToken0, uint128(reserve), address(0)) { }
        catch {
            why = "lend refused";
            return false;
        }
        (,, uint128 supply,,,) = _p().getSideLedger(isToken0);
        lent_ = supply == reserve && _reserve(isToken0) == reserve;
        if (!lent_) why = "the lend was not booked whole";
    }

    function _carriedBy(bool isToken0, LoanId id, uint16 reserveRatio, uint16 lendRatio)
        internal
        returns (Carried memory c_)
    {
        uint256 snap = vm.snapshotState();
        factory.setBorrowLimitBps(reserveRatio, _pairList());
        factory.setLendBorrowBps(lendRatio, _pairList());
        (c_.cap, c_.rate) = (_cap(isToken0), _rate(isToken0));
        _nextBlock(1 days);
        pair.updateState();
        c_.multiplier = _multiplier(isToken0);
        uint256 wallet = _debtToken(isToken0).balanceOf(theBorrower);
        (c_.repaid,) = _repay(theBorrower, id, _loan(id).amount, false);
        c_.paid = wallet - _debtToken(isToken0).balanceOf(theBorrower);
        if (c_.repaid) _check("after a day of interest");
        vm.revertToState(snap);
    }

    function _oneRateWhicheverPartCarriesTheDebt(Shape memory s, bool isToken0) internal returns (bool exercised_) {
        _open(s, true, false);
        if (!_lendTheReserve(isToken0)) return false;
        factory.setBorrowLimitBps(carriedRatioBps, _pairList());
        factory.setLendBorrowBps(0, _pairList());
        int24 tick = _frontier(isToken0) + 3 + _ticksFor(0.3e18);
        uint256 amount = FixedPointMathLib.min(5 * _smallAmount(isToken0), _room(tick, isToken0));
        if (amount < _minAmount(isToken0)) {
            why = "no room";
            return false;
        }
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) {
            why = "loan refused";
            return false;
        }
        _ladder(carol, isToken0, _cap(isToken0) * carriedShareBps / BPS, 1, 160);
        Carried memory byReserves = _carriedBy(isToken0, o.id, carriedRatioBps, 0);
        Carried memory byLends = _carriedBy(isToken0, o.id, 0, carriedRatioBps);
        Carried memory byBoth = _carriedBy(isToken0, o.id, carriedRatioBps / 2, carriedRatioBps - carriedRatioBps / 2);
        _assertSameRate(byReserves, byLends, "carried by the lends alone");
        assertLe(
            byBoth.cap, byReserves.cap, "split between the two parts, the borrowable is the same or one unit under"
        );
        assertLe(byReserves.cap - byBoth.cap, 1, "split between the two parts, the borrowable loses one unit at most");
        if (byBoth.cap == byReserves.cap) _assertSameRate(byReserves, byBoth, "carried by both parts");
        else assertGe(byBoth.rate, byReserves.rate, "one unit less borrowable never reads a lower rate");
        _logOneRate(s, isToken0, [byReserves, byLends, byBoth]);
        exercised_ = true;
    }

    function _logOneRate(Shape memory s, bool isToken0, Carried[3] memory by) internal view {
        string memory line = string.concat("ONE-RATE|", _sideName(s, isToken0));
        line = _two(
            string.concat(line, "|ratio bps, borrowed in bps of the borrowable "),
            carriedRatioBps,
            _bps(_debt(isToken0), by[0].cap)
        );
        line = _two(
            string.concat(line, "|yearly rate in 1e-9 carried by the reserves, by the lends "),
            by[0].rate / 1e18,
            by[1].rate / 1e18
        );
        line = _two(string.concat(line, "|by both, borrowable there "), by[2].rate / 1e18, by[2].cap);
        line = _two(string.concat(line, "|the borrower repays after a day: "), by[0].paid, by[1].paid);
        console2.log(string.concat(line, " ", _n(by[2].paid)));
    }

    function _assertSameRate(Carried memory a, Carried memory b, string memory what) internal pure {
        assertEq(b.cap, a.cap, string.concat(what, ": the same borrowable"));
        assertEq(b.rate, a.rate, string.concat(what, ": the same rate"));
        assertEq(b.multiplier, a.multiplier, string.concat(what, ": a day of interest grows the debt the same"));
        assertEq(b.repaid, a.repaid, string.concat(what, ": the repay lands the same"));
        if (a.repaid) assertEq(b.paid, a.paid, string.concat(what, ": the borrower repays the same amount"));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecBorrowTest is HumanSpecBorrowFixture {
    uint24 internal constant LP = DefaultPairConfig.LP_SWAP_FEE_PIPS;

    uint24 internal constant PROTOCOL = DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;

    uint16 internal constant PENALTY = DefaultPairConfig.LIQUIDATION_PENALTY_BPS;

    uint16 internal constant MAX_PENALTY = FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS;

    uint24 internal constant MAX_LOAN_FEE = FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS;

    uint32 internal constant MAX_PER_TICK = FactoryConstants.MAX_BORROW_PER_TICK_BPS;

    uint32 internal constant MAX_PER_RANGE = FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS;

    uint32 internal constant MAX_LEND_FACTOR = PairConstants.MAX_LEND_FACTOR_BPS;

    uint16 internal constant TOLERANCE = DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS;

    uint16 internal constant MIN_TOLERANCE = FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS;

    uint64 internal constant DECAY = DefaultPairConfig.PRICE_DECAY;

    uint64 internal constant MAX_DECAY = FactoryConstants.MAX_PRICE_DECAY;

    function test_borrow_eachLoanPostsAtLeastTheSwapOfItsAmount_everyCurve() public {
        _everySide(_eachLoanPostsAtLeastItsSwap, "loan against its swap", 6, 20);
    }

    function test_borrow_theSwapPriceRefusesTheCheapestTicks_everyCurve() public {
        _everySide(_costFloorRefusesTheCheapestTicks, "swap price refuses", 0, 1);
    }

    function test_borrow_neverMoreThanTheBorrowable_viewIsWhatALoanAccepts_everyCurve() public {
        _everySide(_neverAboveBorrowable, "never above borrowable", 6, 20);
    }

    function test_borrow_tickBufferKeepsANewLoanAwayFromThePrice_everyCurve() public {
        _everySide(_tickBufferKeepsALoanAway, "tick buffer", 6, 20);
    }

    function test_borrow_collateralIsSetByTheTickPrice_notByTheMarketPrice_everyCurve() public {
        _everySide(_collateralFollowsTheTickPrice, "collateral follows the tick", 6, 20);
    }

    function test_borrow_limitPerTickAndPerGroupOfTicks_everyCurve() public {
        _everySide(_tickAndGroupLimits, "tick and group limits", 6, 10);
    }

    function test_borrow_buyPriceAboveSpotAboveSellPrice_onceTheBlockIsOpened_everyCurve() public {
        _everySide(_bandBracketsThePrice, "band around the spot", 6, 30);
    }

    function test_borrow_inTheBlock_theViewKeepsTheBlockStartBand_theUsedPricesBracketThePoolPrice_everyCurve() public {
        _everySide(_usedPricesBracketThePoolPrice, "used prices bracket the pool price in the block", 6, 32);
    }

    function test_borrow_inTheBlock_theExample_aPushUpOnTheDefaultGrid() public {
        Shape memory s = _loopShape(0);
        assertTrue(_usedPricesBracketThePoolPrice(s, true), "the example runs");
        InBlock memory b = lastInBlock;
        assertEq(b.buy0 / 1e14, 20_659, "the view shows a buy price of 2.0659 for the whole block");
        assertEq(b.sell0 / 1e14, 20_659, "and a sell price of 2.0659");
        assertEq(b.spot1 / 1e14, 22_019, "the push takes the pool price to 2.2019 in the same block");
        assertEq(_netPrice(lastBuyer, true) / 1e14, 22_023, "the next buyer pays 2.2023, from the pool price");
        assertEq(_netPrice(lastSeller, false) / 1e14, 20_655, "the next seller gets 2.0655, from the block's price");
        assertEq(lastFrontier1.live + 1, 85, "a new token1 loan starts at tick 85, past the pool price");
        assertEq(lastFrontier1.bandOnly + 1, 78, "the block's price alone would have opened tick 78");
        assertEq(lastFrontier0.live, lastFrontier0.bandOnly, "a token0 loan keeps the block's sell price");
    }

    function testFuzz_borrow_inTheBlock_theUsedPricesBracketThePoolPrice_anyMatrixPair(uint256 seed, bool up) public {
        _usedPricesBracketThePoolPrice(_seededShape(seed), up);
    }

    function test_borrow_liquidatedWhenTheSlowPriceReachesTheLoan_notWhenTheSpotDoes_everyCurve() public {
        _everySide(_liquidationWaitsForTheSlowPrice, "liquidation on the slow price", 6, 10);
    }

    function test_borrow_interestBringsTheLiquidationCloser_andIsPaidInTheBorrowedToken_everyCurve() public {
        _everySide(_interestBringsTheLiquidationCloser, "interest brings liquidation closer", 6, 10);
    }

    function test_borrow_lentCollateral_yieldPaidAtTheRepay_neverMovesTheLiquidationPrice_everyCurve() public {
        _everySide(_lentCollateralPaysItsYieldAtTheRepay, "lent collateral yield", 6, 6);
    }

    function test_borrow_lentCollateral_repayReturnsSharesWhenItsSideIsLentOut_everyCurve() public {
        _everySide(_lentCollateralComesBackInShares, "lent collateral in shares", 0, 6);
    }

    function test_borrow_unlentYieldLeavesWithAOneTickMove_everyCurve() public {
        _everySide(_unlentYieldLeavesWithAOneTickMove, "yield without a repay", 0, 4);
    }

    function test_borrow_openingFeeGoesToTheProtocol_andPricesALoanOpenedAndRepaid_everyCurve() public {
        _everySide(_openingFeeGoesToTheProtocol, "opening fee", 6, 20);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_borrow_whatBorrowingEverythingBlocks_defaultLimits_everyCurve() public {
        _everySide(_blockingAtDefaultLimits, "blocking, default limits", 0, 10);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_borrow_whatBorrowingEverythingBlocks_largestLimits_everyCurve() public {
        _everySide(_blockingAtLargestLimits, "blocking, largest limits", 0, 10);
    }

    function test_borrow_leverageSwapIsAPlainSwap_sameFeesSameOrders_everyCurve() public {
        _everySide(_leverageSwapIsAPlainSwap, "leverage swap", 6, 20);
    }

    function test_margin_liquidationPriceMovesBothWays_noOpeningFee_noInterestSettled_everyCurve() public {
        _everySide(_marginMovesBothWays, "margin both ways", 6, 20);
    }

    function test_margin_movingCloserObeysANewLoansLimits_everyCurve() public {
        _everySide(_movingCloserObeysANewLoansLimits, "moving closer", 6, 10);
    }

    function test_sameResult_batchOfLoansAgainstSingleLoans_everyCurve() public {
        _everySide(_batchBooksItsSingleLoans, "batch against singles", 6, 20);
    }

    function test_sameResult_routedBorrowAgainstDirectBorrow_everyCurve() public {
        _everySide(_routedBorrowBooksTheDirectBorrow, "routed against direct", 6, 20);
    }

    function test_sameResult_movedLoanAgainstClosedAndReopened_everyCurve() public {
        _everySide(_moveAgainstCloseAndReopen, "move against reopen", 6, 10);
    }

    function test_borrow_severalLoansMeasuredAgainstOneSwap_threeSettings_everyCurve() public {
        uint256 measured;
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                (bool plain,) = _splitAtDefaultCaps(_loopShape(i), d == 0);
                vm.revertToState(root);
                root = vm.snapshotState();
                (bool lent,) = _splitWithLends(_loopShape(i), d == 0);
                vm.revertToState(root);
                root = vm.snapshotState();
                (bool raised,) = _splitAtRaisedCaps(_loopShape(i), d == 0);
                vm.revertToState(root);
                if (plain && lent && raised) ++measured;
            }
        }
        console2.log("CENSUS|several loans against one swap", measured, 2 * CURVES);
        assertGe(measured, 10, "the three settings are measured across the matrix");
    }

    function test_borrow_eachLoanOfASeriesCostsAtLeastItsSwap_theSeriesGainIsMeasured_largestLimits() public {
        SeriesTally memory t = _seriesOnEverySide(_splitAtRaisedCaps);
        assertEq(t.sides, 20, "every side is measured");
        assertGe(t.loansCompared, 150, "the loans of the series are compared with their own swap");
        assertEq(t.sidesWithAnAdvantage, 16, "sides where the series brings more than one swap of its cost");
        assertEq(t.worst, 7533, "the most a series brings over one swap of its cost, in bps");
    }

    function test_borrow_eachLoanOfASeriesCostsAtLeastItsSwap_theSeriesGainIsMeasured_defaultLimits() public {
        SeriesTally memory t = _seriesOnEverySide(_splitAtDefaultCaps);
        assertEq(t.sides, 20, "every side is measured");
        assertGe(t.loansCompared, 1000, "the loans of the series are compared with their own swap");
        assertEq(t.sidesWithAnAdvantage, 2, "sides where the series brings more than one swap of its cost");
        assertEq(t.worst, 145, "the most a series brings over one swap of its cost, in bps");
    }

    function test_borrow_eachLoanOfASeriesCostsAtLeastItsSwap_theSeriesGainIsMeasured_defaultLimitsWithLends() public {
        SeriesTally memory t = _seriesOnEverySide(_splitWithLends);
        assertEq(t.sides, 20, "every side is measured");
        assertGe(t.loansCompared, 1000, "the loans of the series are compared with their own swap");
        assertEq(t.sidesWithAnAdvantage, 10, "sides where the series brings more than one swap of its cost");
        assertEq(t.worst, 728, "the most a series brings over one swap of its cost, in bps");
    }

    function test_borrow_lentCollateralYield_comesBackAtTheRepay_orAsSoonAsTheCollateralIsUnlent_everyCurve() public {
        uint256 seen;
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                why = "";
                uint256 root = vm.snapshotState();
                YieldBack memory y = _yieldBackAtTheRepayOrAtTheUnlend(_loopShape(i), d == 0);
                string memory reason = why;
                vm.revertToState(root);
                if (!y.ok) {
                    console2.log(string.concat("SKIPPED|yield back|", _sideName(_loopShape(i), d == 0), "|", reason));
                    continue;
                }
                ++seen;
                assertGt(y.atTheUnlend, 0, "the yield joins the collateral as soon as the borrower stops lending it");
                assertEq(
                    y.lentGot - y.plainGot,
                    y.atTheUnlend,
                    "the loan still open takes that yield out with a move of one tick"
                );
                assertEq(y.atTheRepay, y.atTheUnlend, "a repay pays the same yield with the collateral");
                if (i == 0 && d == 0) {
                    assertEq(y.posted / 1e16, 66_321, "the example's loan posted 663.21 of collateral");
                    assertEq(y.atTheUnlend / 1e16, 236, "and its lent collateral earned 2.36");
                }
            }
        }
        console2.log("CENSUS|yield back at the repay or at the unlend", seen, 2 * CURVES);
        assertGe(seen, 18, "the rule is exercised across the matrix");
    }

    function test_margin_movingCloserAddsCollateral_onceThePenaltyWasRaised_everyCurve() public {
        Shift[] memory shifts = _shiftOnEverySide(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, false);
        uint256 seen;
        (uint256 least, uint256 most) = (type(uint256).max, 0);
        for (uint256 i; i < shifts.length; ++i) {
            if (!shifts[i].ok) continue;
            ++seen;
            assertGt(shifts[i].moved, shifts[i].held, "once the penalty was raised, moving closer asks for collateral");
            assertEq(shifts[i].paid, shifts[i].moved - shifts[i].held, "the borrower adds exactly what the move asks");
            assertEq(shifts[i].received, 0, "nothing is handed back");
            uint256 bps = _shiftBps(shifts[i]);
            (least, most) = (FixedPointMathLib.min(least, bps), FixedPointMathLib.max(most, bps));
        }
        console2.log(
            "CENSUS|closer after the penalty was raised: sides, least and most added in bps", seen, least, most
        );
        assertEq(seen, 20, "the exception is measured on every side");
        assertEq(least, 2053, "the least a move one tick closer asks, in bps of the collateral held");
        assertEq(most, 2172, "the most a move one tick closer asks, in bps of the collateral held");
        assertEq(shifts[0].held / 1e16, 26_528, "the example's loan held 265.28 of collateral");
        assertEq(shifts[0].paid / 1e16, 5447, "moving it one tick closer asks for 54.47 more");
    }

    function test_margin_movingAwayFreesCollateral_onceThePenaltyWasCut_everyCurve() public {
        Shift[] memory shifts = _shiftOnEverySide(501, true);
        uint256 seen;
        (uint256 least, uint256 most) = (type(uint256).max, 0);
        for (uint256 i; i < shifts.length; ++i) {
            if (!shifts[i].ok) continue;
            ++seen;
            assertLt(shifts[i].moved, shifts[i].held, "once the penalty was cut, moving away hands collateral back");
            assertEq(
                shifts[i].received, shifts[i].held - shifts[i].moved, "the borrower gets exactly what the move frees"
            );
            assertEq(shifts[i].paid, 0, "nothing is added");
            uint256 bps = _shiftBps(shifts[i]);
            (least, most) = (FixedPointMathLib.min(least, bps), FixedPointMathLib.max(most, bps));
        }
        console2.log(
            "CENSUS|away after the penalty was cut: sides, least and most handed back in bps", seen, least, most
        );
        assertEq(seen, 18, "the exception is measured on every side of the 1% grid");
        assertEq(least, 777, "the least a move one tick away hands back, in bps of the collateral held");
        assertEq(most, 777, "the most a move one tick away hands back, in bps of the collateral held");
        assertEq(shifts[0].held / 1e16, 26_528, "the example's loan held 265.28 of collateral");
        assertEq(shifts[0].received / 1e16, 2062, "moving it one tick away hands 20.62 back");
    }

    function test_limits_withTheReservesRatioAtZero_aLendRaisesTheBorrowable_notTheTickNorTheGroupLimit_everyCurve()
        public
    {
        knobs = _kRatios(_none(), 0, DefaultPairConfig.LEND_BORROW_BPS, DefaultPairConfig.LEND_FACTOR_BPS, 0);
        uint256 seen;
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                ZeroRatio memory z = _twoLendsAtTheReservesRatioZero(_loopShape(i), d == 0);
                vm.revertToState(root);
                if (!z.ok || z.oneLend.onTick == 0 || z.oneLend.inRange == 0) continue;
                ++seen;
                _assertZeroRatio(z);
                if (i == 0 && d == 0) {
                    assertEq(
                        _bps(z.oneLend.cap, z.reserve),
                        3599,
                        "the example: one lend makes 36% of the reserve borrowable"
                    );
                    assertEq(_bps(z.twoLends.cap, z.reserve), 6299, "the example: two lends make 63% of it borrowable");
                    assertEq(_bps(z.twoLends.onTick, z.reserve), 93, "the example: one tick still takes 0.93%");
                    assertEq(_bps(z.twoLends.inRange, z.reserve), 238, "the example: one group still takes 2.38%");
                }
            }
        }
        console2.log("CENSUS|lends at the reserves' ratio zero", seen, 2 * CURVES);
        assertEq(seen, 20, "the rule is exercised on every side");
    }

    function _assertZeroRatio(ZeroRatio memory z) internal pure {
        assertEq(z.before.cap, 0, "before any lend nothing is borrowable");
        assertEq(z.before.onTick, 0, "before any lend the tick reads no room");
        assertEq(z.before.inRange, 0, "before any lend the group reads no room");
        assertGt(z.oneLend.cap, 0, "a lend makes something borrowable");
        assertGt(z.twoLends.cap, z.oneLend.cap, "each lend raises the borrowable");
        if (z.oneLend.onTick < z.oneLend.cap) {
            assertEq(z.twoLends.onTick, z.oneLend.onTick, "a second lend leaves the tick's limit where it was");
            assertEq(
                z.oneLend.onTick, z.plain.onTick, "the tick's limit is the one of a pool whose lends count for nothing"
            );
        }
        if (z.oneLend.inRange < z.oneLend.cap) {
            assertEq(z.twoLends.inRange, z.oneLend.inRange, "a second lend leaves the group's limit where it was");
            assertEq(
                z.oneLend.inRange,
                z.plain.inRange,
                "the group's limit is the one of a pool whose lends count for nothing"
            );
        }
    }

    function test_limits_tickAndGroupLimitAreTheDepthTimesTheirSetting_timesTheLends_everyCurveBothTokens() public {
        uint256 ran;
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                Shape memory s = _loopShape(i);
                why = "";
                uint256 root = vm.snapshotState();
                bool ok = _limitsFollowTheirSettings(s, d == 0);
                string memory reason = why;
                vm.revertToState(root);
                console2.log(
                    string.concat(ok ? "RAN|" : "SKIPPED|", "limits computed|", _sideName(s, d == 0), "|", reason)
                );
                if (ok) ++ran;
            }
        }
        console2.log("CENSUS|limits computed", ran, 2 * CURVES);
        assertGe(ran, 18, "the rule is exercised across the matrix");
    }

    function _measuredExample(uint256 d) internal pure returns (uint256[6] memory tick_, uint256[6] memory group_) {
        if (d == 0) {
            return
                ([uint256(863), 1777, 8634, 78_575, 4749, 4749], [uint256(2273), 4680, 22_733, 90_999, 12_503, 12_503]);
        }
        return ([uint256(862), 1776, 8628, 78_515, 4745, 4745], [uint256(2226), 4584, 22_268, 90_999, 12_247, 12_247]);
    }

    function test_limits_theOwnersExample_oneTickTakesNineThenSeventeenThenEightySixThenSevenHundredEightySix() public {
        uint256[6] memory borrowable = [uint256(84_999), 174_999, 99_999, 90_999, 54_999, 54_999];
        for (uint256 d; d < 2; ++d) {
            uint256 root = vm.snapshotState();
            Example memory e = _ownersExample(d == 0);
            vm.revertToState(root);
            (uint256[6] memory tick, uint256[6] memory group) = _measuredExample(d);
            for (uint256 step; step < 6; ++step) {
                assertEq(e.borrowable[step], borrowable[step], "the borrowable of the example, in 1e-5 of the reserve");
                assertEq(e.tick[step], tick[step], "what one tick takes in the example, in 1e-5 of the reserve");
                assertEq(e.group[step], group[step], "what one group takes in the example, in 1e-5 of the reserve");
            }
        }
    }

    function test_rate_followsTheBorrowedOverTheTotalBorrowable_everyCurveBothTokens() public {
        uint256 ran;
        uint256 reachedTheTop;
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                Shape memory s = _loopShape(i);
                why = "";
                uint256 root = vm.snapshotState();
                (bool ok, Climb memory m) = _climbedRate(s, d == 0);
                string memory reason = why;
                vm.revertToState(root);
                console2.log(string.concat(ok ? "RAN|" : "SKIPPED|", "rate|", _sideName(s, d == 0), "|", reason));
                if (ok) ++ran;
                if (m.reachedTheTop) ++reachedTheTop;
            }
        }
        console2.log("CENSUS|rate: ran, reached the whole borrowable", ran, reachedTheTop, 2 * CURVES);
        assertGe(ran, 19, "the rule is exercised across the matrix");
        assertGe(reachedTheTop, 19, "the whole borrowable is borrowed across the matrix");
    }

    function test_rate_theOwnersExample_halfBorrowedThenTheWholeBorrowable_bothTokens() public {
        knobs = _kRatios(_none(), 1000, 9000, uint32(BPS), uint16(BPS));
        for (uint256 d; d < 2; ++d) {
            Shape memory s = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
            uint256 root = vm.snapshotState();
            (bool ok, Climb memory m) = _climbedRate(s, d == 0);
            vm.revertToState(root);
            assertTrue(ok, "the example runs");
            assertGe(m.borrowableBpsOfTheReserve, 9999, "a tenth of the reserve plus nine tenths of the lends");
            assertLe(m.borrowableBpsOfTheReserve, 10_000, "the borrowable is the size of the reserve");
            assertEq(m.rateAtHalf * BPS / RAY, 833, "with half the borrowable borrowed the rate is 8.33% a year");
            assertTrue(m.reachedTheTop, "the whole borrowable is borrowed");
            assertEq(m.rateAtTheTop * BPS / RAY, 20_000, "with all of it borrowed the rate is the curve's top");
        }
    }

    function test_rate_oneRatePerToken_theSameWhicheverPartCarriesTheDebt_everyCurve() public {
        _everySide(_oneRateWhicheverPartCarriesTheDebt, "one rate whichever part carries the debt", 6, 25);
    }

    function testFuzz_borrow_eachLoanPostsAtLeastTheSwapOfItsAmount_anyMatrixPair(uint256 seed, bool isToken0) public {
        _eachLoanPostsAtLeastItsSwap(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_neverMoreThanTheBorrowable_anyMatrixPair(uint256 seed, bool isToken0) public {
        _neverAboveBorrowable(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_tickBufferKeepsANewLoanAwayFromThePrice_anyMatrixPair(uint256 seed, bool isToken0) public {
        _tickBufferKeepsALoanAway(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_collateralIsSetByTheTickPrice_anyMatrixPair(uint256 seed, bool isToken0) public {
        _collateralFollowsTheTickPrice(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_limitPerTickAndPerGroupOfTicks_anyMatrixPair(uint256 seed, bool isToken0) public {
        _tickAndGroupLimits(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_buyPriceAboveSpotAboveSellPrice_anyMatrixPair(uint256 seed, bool startUp) public {
        _bandBracketsThePrice(_seededShape(seed), startUp);
    }

    function testFuzz_borrow_liquidatedOnTheSlowPrice_anyMatrixPair(uint256 seed, bool isToken0) public {
        _liquidationWaitsForTheSlowPrice(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_interestBringsTheLiquidationCloser_anyMatrixPair(uint256 seed, bool isToken0) public {
        _interestBringsTheLiquidationCloser(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_lentCollateralYieldPaidAtTheRepay_anyMatrixPair(uint256 seed, bool isToken0) public {
        _lentCollateralPaysItsYieldAtTheRepay(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_openingFeeGoesToTheProtocol_anyMatrixPair(uint256 seed, bool isToken0) public {
        _openingFeeGoesToTheProtocol(_seededShape(seed), isToken0);
    }

    function testFuzz_borrow_leverageSwapIsAPlainSwap_anyMatrixPair(uint256 seed, bool isToken0) public {
        _leverageSwapIsAPlainSwap(_seededShape(seed), isToken0);
    }

    function testFuzz_margin_liquidationPriceMovesBothWays_anyMatrixPair(uint256 seed, bool isToken0) public {
        _marginMovesBothWays(_seededShape(seed), isToken0);
    }

    function testFuzz_margin_movingCloserObeysANewLoansLimits_anyMatrixPair(uint256 seed, bool isToken0) public {
        _movingCloserObeysANewLoansLimits(_seededShape(seed), isToken0);
    }

    function testFuzz_sameResult_batchOfLoansAgainstSingleLoans_anyMatrixPair(uint256 seed, bool isToken0) public {
        _batchBooksItsSingleLoans(_seededShape(seed), isToken0);
    }

    function testFuzz_sameResult_routedBorrowAgainstDirectBorrow_anyMatrixPair(uint256 seed, bool isToken0) public {
        _routedBorrowBooksTheDirectBorrow(_seededShape(seed), isToken0);
    }

    function testFuzz_sameResult_movedLoanAgainstClosedAndReopened_anyMatrixPair(uint256 seed, bool isToken0) public {
        _moveAgainstCloseAndReopen(_seededShape(seed), isToken0);
    }

    function test_borrow_groupPastTheCurveReach_refusesANewLoanAndAMoveOnATickWithDepth_aLoanAlreadyOpenRepays()
        public
    {
        _open(Shape({ tier: 10_000, curve: 8, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 18 }), true, false);
        (int24 tick, Opened memory open) = _aLoanOnATickWithRoomUnderGroupsOfTen(false);
        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE, _pairList());
        _assertNoNewLoanNorMoveOnATickWhoseGroupIsPastTheReach(open.id, tick, false);
        _assertTheLoanAlreadyOpenRepays(open, false);
    }

    function _aLoanOnATickWithRoomUnderGroupsOfTen(bool isToken0) internal returns (int24 tick_, Opened memory open_) {
        uint256 amount = _smallAmount(isToken0);
        int24 frontier = _frontier(isToken0);
        tick_ = frontier;
        while (tick_ < frontier + 40 && _room(tick_, isToken0) < 2 * amount) {
            ++tick_;
        }
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick_, isToken0);
        console2.log("HS|past-reach|groups of ten: room on the tick, on its group", onTick, inRange);
        assertGe(onTick, 2 * amount, "with groups of ten ticks a tick near the price has room of its own");
        assertGe(inRange, 2 * amount, "and so does its group");
        open_ = _borrow(bob, isToken0, amount, tick_);
        assertTrue(open_.ok, "a loan opens on that tick");
    }

    function _assertNoNewLoanNorMoveOnATickWhoseGroupIsPastTheReach(LoanId id, int24 tick, bool isToken0) internal {
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, isToken0);
        assertEq(
            onTick, 0, "with the widest groups the group's far edge is past the curve's reach: the tick has no room"
        );
        assertEq(inRange, 0, "nor does its group");
        assertEq(
            _probe(carol, isToken0, _smallAmount(isToken0), tick).err,
            IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector,
            "a new loan on that tick is refused"
        );
        uint256 snap = vm.snapshotState();
        (bool moved,, bytes4 err,) = _move(bob, id, tick + 1);
        vm.revertToState(snap);
        assertFalse(moved, "the open loan cannot be moved to the next tick");
        assertEq(err, IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, "the limit refuses the move");
    }

    function _assertTheLoanAlreadyOpenRepays(Opened memory open, bool isToken0) internal {
        uint256 collateralBefore = _collat(isToken0).balanceOf(bob);
        (bool repaid, bytes4 err) = _repay(bob, open.id, _loan(open.id).amount, true);
        assertTrue(repaid, "the loan already open is never checked again: it repays");
        assertEq(err, bytes4(0), "with no refusal");
        assertFalse(_active(open.id), "and is closed");
        assertEq(_collat(isToken0).balanceOf(bob) - collateralBefore, open.collateral, "Bob gets his collateral back");
    }

    function _defaultFees(uint16 penaltyBps) internal pure returns (Knobs memory k_) {
        k_ = _kFees(penaltyBps, LP, PROTOCOL);
    }

    function _drawnFees(uint256 draw) internal pure returns (Knobs memory k_) {
        uint256 penalty = bound(draw, 1, MAX_PENALTY);
        uint256 worst = bound(draw >> 16, 1, penalty * 100 - 1);
        uint256 kind = (draw >> 48) % 3;
        if (kind == 2 && worst < 2) kind = 0;
        if (kind == 0) {
            uint256 lp = bound(draw >> 56, 1, worst);
            k_ = _kFees(uint16(penalty), uint24(lp), uint24(worst - lp));
        } else if (kind == 1) {
            uint256 protocol = bound(draw >> 56, 0, worst - 1);
            uint256 out = worst - protocol;
            k_ = _kDynamic(
                _kFees(uint16(penalty), uint24(bound(draw >> 88, 1, out)), uint24(protocol)),
                uint24(out),
                uint64(bound(draw >> 120, 1, MAX_FEE_GAMMA))
            );
        } else {
            uint256 surcharge = bound(draw >> 56, 1, worst - 1);
            uint256 lp = bound(draw >> 88, 1, worst - surcharge);
            k_ = _kUtilization(_kFees(uint16(penalty), uint24(lp), uint24(worst - surcharge - lp)), uint24(surcharge));
        }
    }

    function _drawnBand(Knobs memory k, uint256 draw) internal pure returns (Knobs memory k_) {
        uint256 kind = draw % 4;
        uint256 tolerance =
            kind == 0 ? GUARD_OFF : bound(draw >> 8, MIN_TOLERANCE, kind == 3 ? uint256(GUARD_OFF) - 1 : 2000);
        k_ = _kBand(k, uint16(tolerance), uint64(bound(draw >> 40, 1, MAX_DECAY)));
    }

    function _drawnRatios(uint256 draw, uint256 lowestLendRatio, uint256 lowestLendFactor)
        internal
        pure
        returns (Knobs memory k_)
    {
        k_ = _kRatios(
            _none(),
            uint16(bound(draw, 0, BPS - 1)),
            uint16(bound(draw >> 16, lowestLendRatio, BPS)),
            uint32(bound(draw >> 32, lowestLendFactor, (draw >> 250) % 2 == 0 ? 3 * BPS : MAX_LEND_FACTOR)),
            uint16(bound(draw >> 64, 0, BPS))
        );
    }

    function _drawnLimits(Knobs memory k, uint256 draw) internal pure returns (Knobs memory k_) {
        k_ = _kLimits(
            k,
            uint32(bound(draw, 0, MAX_PER_TICK)),
            uint32(bound(draw >> 32, 0, MAX_PER_RANGE)),
            uint16(bound(draw >> 64, 1, TickMath.MAX_RANGE_SIZE))
        );
    }

    function _drawnInterest(uint256 draw) internal pure returns (Knobs memory k_) {
        uint256 baseBps = bound(draw, 0, FactoryConstants.MAX_INTEREST_RATE_BPS);
        uint256 optimalBps = bound(draw >> 32, 0, FactoryConstants.MAX_INTEREST_RATE_BPS - baseBps);
        k_ = _kInterest(
            _none(),
            uint24(bound(draw >> 64, 0, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS)),
            uint16(bound(draw >> 96, 1, BPS - 1)),
            uint32(baseBps),
            uint32(optimalBps),
            uint32(bound(draw >> 128, 0, FactoryConstants.MAX_INTEREST_RATE_BPS - baseBps - optimalBps))
        );
    }

    function test_settings_oneLoanPostsAtLeastItsSwap_penaltyTable_everyCurve() public {
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kLoanFee(_kBuffer(_kFees(1, 1, 0), 0), MAX_LOAN_FEE, MAX_LOAN_FEE),
            _none(),
            "one loan against its swap, penalty 0.01%, swap fee 0.0001%, gap 0, opening fee 10%",
            true,
            1
        );
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kBuffer(_defaultFees(501), 0),
            _none(),
            "one loan against its swap, penalty 5.01% just above the 5% swap fee, gap 0",
            true,
            1
        );
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kLoanFee(_defaultFees(MAX_PENALTY), 0, 0),
            _none(),
            "one loan against its swap, penalty 40%, opening fee 0",
            true,
            10
        );
    }

    function test_settings_oneLoanPostsAtLeastItsSwap_staticSwapFeeTable_everyCurve() public {
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kFees(PENALTY, 1, 0),
            _none(),
            "one loan against its swap, swap fee 0.0001%",
            true,
            10
        );
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kFees(PENALTY, 1, 149_998),
            _none(),
            "one loan against its swap, protocol swap fee 14.9998% above the LP fee 0.0001%",
            true,
            1
        );
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kFees(MAX_PENALTY, 300_000, 99_999),
            _none(),
            "one loan against its swap, swap fee 39.9999% under the penalty 40%",
            true,
            1
        );
    }

    function test_settings_oneLoanPostsAtLeastItsSwap_dynamicFeeAndSurchargeTable_everyCurve() public {
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kDynamic(_kFees(MAX_PENALTY, 1, 0), 399_999, 23e14),
            _none(),
            "one loan against its swap, dynamic swap fee from 0.0001% to 39.9999%",
            true,
            1
        );
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kUtilization(_defaultFees(PENALTY), 99_999),
            _none(),
            "one loan against its swap, 5% swap fee plus a 9.9999% surcharge",
            true,
            1
        );
    }

    function test_settings_oneLoanPostsAtLeastItsSwap_bandSpeedTable_everyCurve() public {
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kBand(_none(), GUARD_OFF, 1),
            _none(),
            "one loan against its swap, band of 1 second",
            true,
            10
        );
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kBand(_none(), GUARD_OFF, MAX_DECAY),
            _none(),
            "one loan against its swap, band of one hour",
            true,
            10
        );
        _everySideAt(
            _eachLoanPostsAtLeastItsSwap,
            _kBand(_defaultFees(PENALTY), TOLERANCE, DECAY),
            _none(),
            "one loan against its swap, spread guard at 10%, band of 120 seconds",
            true,
            10
        );
    }

    function testFuzz_settings_oneLoanPostsAtLeastItsSwap_anyPenaltyAnySwapFeeAnyBandSpeed(
        uint256 seed,
        bool isToken0,
        uint256 draw,
        uint256 more
    ) public {
        knobs = _kLoanFee(
            _kBuffer(
                _kBand(_drawnFees(draw), GUARD_OFF, uint64(bound(more, 1, MAX_DECAY))),
                int16(uint16(bound(more >> 16, 0, 12)))
            ),
            uint24(bound(more >> 32, 0, MAX_LOAN_FEE)),
            uint24(bound(more >> 64, 0, MAX_LOAN_FEE))
        );
        _fuzzCensus("ONE_LOAN_SWAP", _eachLoanPostsAtLeastItsSwap(_seededShape(seed), isToken0));
    }

    function test_settings_severalLoansAgainstOneSwap_measuredAcrossPenaltySwapFeeAndLimits_threeCurves() public {
        for (uint256 limits; limits < 2; ++limits) {
            splitRaised = limits == 1;
            string memory tail = limits == 1 ? ", largest limits" : ", default limits";
            splitTag = string.concat("penalty 15%, swap fee 5%", tail);
            _everySideAt(_splitAtTheSettings, _defaultFees(PENALTY), _none(), splitTag, false, 0);
            splitTag = string.concat("penalty 5.01%, swap fee 5%", tail);
            _everySideAt(_splitAtTheSettings, _defaultFees(501), _none(), splitTag, false, 0);
            splitTag = string.concat("penalty 40%, swap fee 5%", tail);
            _everySideAt(_splitAtTheSettings, _defaultFees(MAX_PENALTY), _none(), splitTag, false, 0);
            splitTag = string.concat("penalty 15%, swap fee 0.0001%", tail);
            _everySideAt(_splitAtTheSettings, _kFees(PENALTY, 1, 0), _none(), splitTag, false, 0);
            splitTag = string.concat("penalty 15%, swap fee 14.9999%", tail);
            _everySideAt(_splitAtTheSettings, _kFees(PENALTY, 142_499, PROTOCOL), _none(), splitTag, false, 0);
        }
    }

    function test_settings_neverMoreThanTheBorrowable_ratiosTable_threeCurves() public {
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), 0, 0, 0, 0),
            _none(),
            "never above borrowable, every ratio at zero",
            false,
            1
        );
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), 0, uint16(BPS), uint32(BPS), uint16(BPS)),
            _none(),
            "never above borrowable, reserves' ratio 0, lends' ratio 100%, lend budget full",
            false,
            1
        );
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), 8500, 9000, uint32(BPS), 5000),
            _none(),
            "never above borrowable, default ratios, half the lend budget used",
            false,
            1
        );
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), uint16(BPS - 1), uint16(BPS), MAX_LEND_FACTOR, 100),
            _none(),
            "never above borrowable, reserves' ratio 99.99%, lends' ratio 100%, lend factor 100 times",
            false,
            1
        );
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), uint16(BPS - 1), 0, uint32(BPS), uint16(BPS)),
            _none(),
            "never above borrowable, lends' ratio 0 with a full lend budget",
            false,
            1
        );
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), 5000, 9000, 0, 0),
            _none(),
            "never above borrowable, lend factor 0",
            false,
            1
        );
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), 1, uint16(BPS), uint32(BPS), uint16(BPS)),
            _none(),
            "never above borrowable, reserves' ratio 0.01%, lend budget full",
            false,
            1
        );
        _everySideAt(
            _neverAboveBorrowable,
            _kRatios(_none(), 9000, 5000, 2 * uint32(BPS), uint16(BPS)),
            _none(),
            "never above borrowable, reserves' ratio 90% above the lends' ratio 50%, lend factor 2 times",
            false,
            1
        );
    }

    function test_settings_borrowableIsTheReservesPartPlusTheLendsPart_everyCurve() public {
        _everySideAt(
            _borrowableFollowsItsThreeSettings, _none(), _none(), "borrowable follows its three settings", true, 16
        );
        _everySideAt(
            _borrowableFollowsItsThreeSettings,
            _kRatios(_none(), 9000, 5000, 2 * uint32(BPS), 0),
            _none(),
            "borrowable follows its three settings, reserves' ratio above the lends' ratio",
            true,
            16
        );
    }

    function test_settings_reservesRatioCutUnderTheBorrowed_noNewLoanNothingClosed_everyCurve() public {
        _everySideAt(
            _ratioCutUnderTheDebt, _none(), _none(), "reserves' ratio cut to zero under the borrowed", true, 10
        );
    }

    function testFuzz_settings_neverMoreThanTheBorrowable_anyReservesRatioAnyLendsRatioAnyLendFactor(
        uint256 seed,
        bool isToken0,
        uint256 draw
    ) public {
        knobs = _drawnRatios(draw, 0, 0);
        _fuzzCensus("BORROWABLE", _neverAboveBorrowable(_seededShape(seed), isToken0));
    }

    function testFuzz_settings_borrowableIsTheReservesPartPlusTheLendsPart_anyRatios(
        uint256 seed,
        bool isToken0,
        uint256 draw
    ) public {
        knobs = _drawnRatios(draw, 1, 4);
        knobs.lendShareBps = 0;
        _fuzzCensus("BORROWABLE_PARTS", _borrowableFollowsItsThreeSettings(_seededShape(seed), isToken0));
    }

    function test_settings_lentCollateralRepayIsNeverBlocked_ratiosTable_everyCurve() public {
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked, _none(), _none(), "lent collateral repaid, default ratios", true, 6
        );
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked,
            _kRatios(_none(), uint16(BPS - 1), uint16(BPS), MAX_LEND_FACTOR, 0),
            _none(),
            "lent collateral repaid, every ratio at its maximum",
            true,
            6
        );
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked,
            _kRatios(_none(), 5000, 0, uint32(BPS), 0),
            _none(),
            "lent collateral repaid, lends' ratio 0",
            true,
            6
        );
    }

    function test_settings_lentCollateralRepayIsNeverBlocked_reservesRatioZeroAndInvertedRatios_everyCurve() public {
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked,
            _kRatios(_none(), 0, uint16(BPS), uint32(BPS), 5000),
            _none(),
            "lent collateral repaid, reserves' ratio 0, half the lend budget used",
            true,
            1
        );
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked,
            _kRatios(_none(), 9000, 5000, 2 * uint32(BPS), 0),
            _none(),
            "lent collateral repaid, reserves' ratio above the lends' ratio",
            true,
            6
        );
    }

    function test_settings_lentCollateralRepayIsNeverBlocked_ratiosCutAfterTheLend_everyCurve() public {
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked,
            _none(),
            _kRatios(_none(), 8500, 9000, 0, 0),
            "lent collateral repaid, lend factor cut to 0 after the lend",
            true,
            6
        );
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked,
            _none(),
            _kRatios(_none(), 0, 9000, uint32(BPS), 0),
            "lent collateral repaid, reserves' ratio cut to 0 after the lend",
            true,
            6
        );
        _everySideAt(
            _lentCollateralRepayIsNeverBlocked,
            _none(),
            _kRatios(_none(), 8500, 0, uint32(BPS), 0),
            "lent collateral repaid, lends' ratio cut to 0 after the lend",
            true,
            6
        );
    }

    function testFuzz_settings_lentCollateralRepayIsNeverBlocked_anyRatiosBeforeAndAfterTheLend(
        uint256 seed,
        bool isToken0,
        uint256 draw,
        uint256 later
    ) public {
        knobs = _drawnRatios(draw, 0, 0);
        knobs.lendShareBps = uint16(bound(draw >> 64, 0, 9000));
        if (later % 2 == 1) {
            lateKnobs = _drawnRatios(later >> 8, 0, 0);
            lateKnobs.lendShareBps = 0;
        }
        _fuzzCensus("LENT_COLLATERAL_REPAY", _lentCollateralRepayIsNeverBlocked(_seededShape(seed), isToken0));
    }

    function test_settings_lendingTheCollateralFollowsTheLendBudget_lendFactorTable_everyCurve() public {
        _everySideAt(
            _lendingTheCollateralFollowsTheLendBudget,
            _kRatios(_none(), 8500, 9000, 0, 0),
            _none(),
            "collateral lent after the opening, lend factor 0",
            true,
            10
        );
        _everySideAt(
            _lendingTheCollateralFollowsTheLendBudget,
            _kRatios(_none(), 8500, 9000, uint32(BPS), uint16(BPS)),
            _none(),
            "collateral lent after the opening, lend budget already full",
            true,
            10
        );
        _everySideAt(
            _lendingTheCollateralFollowsTheLendBudget,
            _kRatios(_none(), 8500, 9000, MAX_LEND_FACTOR, 0),
            _none(),
            "collateral lent after the opening, lend factor 100 times",
            true,
            10
        );
    }

    function test_settings_lentCollateralYield_rateCurveAndProtocolShareTable_everyCurve() public {
        _everySideAt(
            _lentCollateralPaysItsYieldAtTheRepay,
            _kInterest(_none(), 0, 9000, 0, 1500, 18_500),
            _none(),
            "lent collateral yield, protocol share 0",
            true,
            4
        );
        _everySideAt(
            _lentCollateralPaysItsYieldAtTheRepay,
            _kInterest(_none(), 900_000, uint16(BPS - 1), FactoryConstants.MAX_INTEREST_RATE_BPS, 0, 0),
            _none(),
            "lent collateral yield, flat rate 1000% a year, protocol share 90%",
            true,
            1
        );
        _everySideAt(
            _lentCollateralPaysItsYieldAtTheRepay,
            _kInterest(_none(), 150_000, 1, 5000, 3000, 2000),
            _none(),
            "lent collateral yield, base rate above the slopes, optimal point 0.01%",
            true,
            1
        );
    }

    function testFuzz_settings_lentCollateralYield_anyRateCurveAnyProtocolShare(
        uint256 seed,
        bool isToken0,
        uint256 draw
    ) public {
        knobs = _drawnInterest(draw);
        _fuzzCensus("LENT_YIELD", _lentCollateralPaysItsYieldAtTheRepay(_seededShape(seed), isToken0));
    }

    function test_settings_yieldTakenWithoutRepaying_measuredAcrossTheProtocolShare_threeCurves() public {
        _everySideAt(
            _unlentYieldLeavesWithAOneTickMove,
            _kInterest(_none(), 0, 9000, 0, 1500, 18_500),
            _none(),
            "yield without a repay, protocol share 0",
            false,
            0
        );
        _everySideAt(
            _unlentYieldLeavesWithAOneTickMove,
            _kInterest(_none(), 900_000, 9000, 0, 1500, 18_500),
            _none(),
            "yield without a repay, protocol share 90%",
            false,
            0
        );
        _everySideAt(
            _unlentYieldLeavesWithAOneTickMove,
            _kInterest(_none(), 150_000, 9000, 0, 0, 0),
            _none(),
            "yield without a repay, interest rate 0",
            false,
            0
        );
    }

    function test_settings_tickBuffer_table_everyCurve() public {
        _everySideAt(_tickBufferKeepsALoanAway, _kBuffer(_none(), 0), _none(), "tick buffer 0", true, 10);
        _everySideAt(_tickBufferKeepsALoanAway, _kBuffer(_none(), 1), _none(), "tick buffer 1", true, 10);
        _everySideAt(
            _tickBufferKeepsALoanAway,
            _kBuffer(_none(), DefaultPairConfig.TICK_BUFFER),
            _none(),
            "tick buffer 7, the default",
            true,
            10
        );
        _everySideAt(_tickBufferKeepsALoanAway, _kBuffer(_none(), 50), _none(), "tick buffer 50", true, 1);
        _everySideAt(
            _tickBufferKeepsALoanAway,
            _kBuffer(_none(), type(int16).max),
            _none(),
            "tick buffer 32767, the largest",
            true,
            1
        );
    }

    function test_settings_tickBuffer_atItsFloorUnderTheSpreadGuard_everyCurve() public {
        _everySideAt(
            _tickBufferKeepsALoanAway,
            _kBand(_defaultFees(PENALTY), TOLERANCE, DECAY),
            _none(),
            "tick buffer at its floor with the spread guard at 10%",
            true,
            10
        );
        _everySideAt(
            _tickBufferKeepsALoanAway,
            _kBand(_defaultFees(PENALTY), MIN_TOLERANCE, 1),
            _none(),
            "tick buffer at its floor with the spread guard at 1% and a band of 1 second",
            true,
            10
        );
    }

    function test_settings_tickBufferRaisedAfterTheOpening_everyCurve() public {
        _everySideAt(_bufferRaisedAfterTheOpening, _none(), _none(), "tick buffer raised after the opening", true, 4);
    }

    function test_settings_tickBufferFloor_followsTheSwapFeeAndTheCorrectionDelay_everyCurve() public {
        _everySideAt(_bufferFloorFollowsItsCouplings, _none(), _none(), "tick buffer floor", true, 10);
    }

    function testFuzz_settings_tickBuffer_anyBuffer(uint256 seed, bool isToken0, uint256 draw) public {
        knobs = _kBuffer(_none(), int16(uint16(bound(draw >> 8, 0, draw % 2 == 0 ? 64 : 32_767))));
        _fuzzCensus("TICK_BUFFER", _tickBufferKeepsALoanAway(_seededShape(seed), isToken0));
    }

    function test_settings_tickBuffer_aGapOf3337Ticks_leavesNoRoomRightPastIt() public {
        uint256 seed = 5_561_232_275_207_812_348_269_825_441_156_576_822_089;
        uint256 draw =
            16_871_192_919_040_470_295_423_656_868_307_292_770_085_097_621_372_520_697_426_846_566_475_065_264_447;
        uint256 root = vm.snapshotState();
        testFuzz_settings_tickBuffer_anyBuffer(seed, true, draw);
        vm.revertToState(root);
        knobs = _kBuffer(_none(), int16(uint16(bound(draw >> 8, 0, 32_767))));
        assertEq(knobs.tickBuffer, 3337, "the draw sets a gap of 3337 ticks of 1%");
        assertFalse(_tickBufferKeepsALoanAway(_seededShape(seed), true), "a loan landed right past the gap");
        assertEq(why, "no room right past the gap", "the curve prices no room that far from the price");
    }

    function testFuzz_settings_groupLimitReadFromEachOfItsTicks_anyShapeAnyLimitsAnyGroupSize(
        uint256 seed,
        bool isToken0,
        uint256 draw
    ) public {
        if (draw % 3 != 0) knobs = _drawnLimits(_none(), draw >> 2);
        _fuzzCensus("GROUP_READINGS", _groupNeverAboveItsHighestReading(_seededShape(seed), isToken0));
    }

    function testFuzz_settings_tickBufferRaisedAfterTheOpening_anyRaise(uint256 seed, bool isToken0, uint256 draw)
        public
    {
        raiseWad = bound(draw, 1, 0.5e18);
        _fuzzCensus("TICK_BUFFER_RAISED", _bufferRaisedAfterTheOpening(_seededShape(seed), isToken0));
    }

    function test_settings_bandAroundTheSpot_bandSpeedTable_everyCurve() public {
        _everySideAt(
            _bandBracketsThePrice, _kBand(_none(), GUARD_OFF, 1), _none(), "band around the spot, 1 second", true, 20
        );
        _everySideAt(
            _bandBracketsThePrice,
            _kBand(_none(), GUARD_OFF, MAX_DECAY),
            _none(),
            "band around the spot, one hour",
            true,
            20
        );
    }

    function test_settings_bandAroundTheSpot_underTheSpreadGuardTable_everyCurve() public {
        _everySideAt(
            _bandBracketsThePrice,
            _kBand(_defaultFees(PENALTY), TOLERANCE, DECAY),
            _none(),
            "band around the spot, 120 seconds, spread guard 10%",
            true,
            10
        );
        _everySideAt(
            _bandBracketsThePrice,
            _kBand(_defaultFees(PENALTY), MIN_TOLERANCE, DECAY),
            _none(),
            "band around the spot, 120 seconds, spread guard 1%",
            true,
            1
        );
        _everySideAt(
            _bandBracketsThePrice,
            _kBand(_defaultFees(PENALTY), MIN_TOLERANCE, 1),
            _none(),
            "band around the spot, 1 second, spread guard 1%",
            true,
            1
        );
        _everySideAt(
            _bandBracketsThePrice,
            _kBand(_defaultFees(PENALTY), TOLERANCE, MAX_DECAY),
            _none(),
            "band around the spot, one hour, spread guard 10%",
            true,
            1
        );
    }

    function test_settings_bandAroundTheSpot_bandSpeedChangedOnTheWay_everyCurve() public {
        _everySideAt(
            _bandBracketsThePrice,
            _none(),
            _kBand(_none(), GUARD_OFF, 1),
            "band around the spot, 120 seconds then 1 second",
            true,
            20
        );
        _everySideAt(
            _bandBracketsThePrice,
            _none(),
            _kBand(_none(), GUARD_OFF, MAX_DECAY),
            "band around the spot, 120 seconds then one hour",
            true,
            20
        );
        _everySideAt(
            _bandBracketsThePrice,
            _kBand(_none(), GUARD_OFF, MAX_DECAY),
            _kBand(_none(), GUARD_OFF, 1),
            "band around the spot, one hour then 1 second",
            true,
            20
        );
    }

    function testFuzz_settings_bandAroundTheSpot_anyBandSpeedAnyTolerance(
        uint256 seed,
        bool startUp,
        uint256 draw,
        uint256 later
    ) public {
        knobs = _drawnBand(_none(), draw);
        if (later % 2 == 1) lateKnobs = _kBand(_none(), knobs.toleranceBps, uint64(bound(later >> 8, 1, MAX_DECAY)));
        _fuzzCensus("BAND", _bandBracketsThePrice(_seededShape(seed), startUp));
    }

    function test_settings_inTheBlock_theUsedPricesBracketThePoolPrice_bandSpeedAndGuardTable_everyCurve() public {
        _everySideAt(
            _usedPricesBracketThePoolPrice,
            _kBand(_none(), GUARD_OFF, 1),
            _none(),
            "used prices in the block, band of 1 second",
            true,
            20
        );
        _everySideAt(
            _usedPricesBracketThePoolPrice,
            _kBand(_none(), GUARD_OFF, MAX_DECAY),
            _none(),
            "used prices in the block, band of one hour",
            true,
            20
        );
        _everySideAt(
            _usedPricesBracketThePoolPrice,
            _kBand(_defaultFees(PENALTY), TOLERANCE, DECAY),
            _none(),
            "used prices in the block, spread guard 10%, band of 120 seconds",
            true,
            20
        );
        _everySideAt(
            _usedPricesBracketThePoolPrice,
            _kBand(_defaultFees(PENALTY), MIN_TOLERANCE, DECAY),
            _none(),
            "used prices in the block, spread guard 1%, band of 120 seconds",
            true,
            20
        );
    }

    function testFuzz_settings_inTheBlock_theUsedPricesBracketThePoolPrice_anyBandSpeedAnyGuard(
        uint256 seed,
        bool up,
        uint256 draw
    ) public {
        knobs = _drawnBand(_defaultFees(PENALTY), draw);
        _fuzzCensus("IN_BLOCK", _usedPricesBracketThePoolPrice(_seededShape(seed), up));
    }

    function test_settings_groupLimitReadFromEachOfItsTicks_fortyEightDraws() public {
        uint256 ran;
        for (uint256 i; i < 48; ++i) {
            uint256 seed = uint256(keccak256(abi.encode("group readings draws", i)));
            knobs = seed % 3 == 0 ? _none() : _drawnLimits(_none(), seed >> 2);
            worstGroupSpread = 0;
            why = "";
            uint256 root = vm.snapshotState();
            bool ok = _groupNeverAboveItsHighestReading(_seededShape(seed >> 96), (seed >> 90) % 2 == 0);
            string memory reason = why;
            vm.revertToState(root);
            if (ok) ++ran;
            else console2.log(string.concat("DRAW-SKIPPED|group readings|", reason));
        }
        delete knobs;
        console2.log("DRAWS|group readings|ran, drawn", ran, 48);
        assertGe(ran, 40, "forty of the forty-eight draws read a whole group");
    }

    function _slowPriceRow(uint16 toleranceBps, uint64 decay, string memory name, uint256 atLeast) internal {
        _everySideAt(
            _liquidationWaitsForTheSlowPrice,
            toleranceBps == GUARD_OFF
                ? _kBand(_none(), toleranceBps, decay)
                : _kBand(_defaultFees(PENALTY), toleranceBps, decay),
            _none(),
            string.concat("liquidation on the slow price, ", name),
            true,
            atLeast
        );
    }

    function test_settings_liquidatedOnTheSlowPrice_spreadGuardAtItsProductionValue_everyCurve() public {
        _slowPriceRow(TOLERANCE, DECAY, "spread guard 10%, band of 120 seconds", 4);
        _slowPriceRow(TOLERANCE, 1, "spread guard 10%, band of 1 second", 1);
        _slowPriceRow(TOLERANCE, MAX_DECAY, "spread guard 10%, band of one hour", 1);
    }

    function test_settings_liquidatedOnTheSlowPrice_spreadGuardAtItsMinimum_everyCurve() public {
        _slowPriceRow(MIN_TOLERANCE, DECAY, "spread guard 1%, band of 120 seconds", 4);
        _slowPriceRow(MIN_TOLERANCE, 1, "spread guard 1%, band of 1 second", 1);
        _slowPriceRow(MIN_TOLERANCE, MAX_DECAY, "spread guard 1%, band of one hour", 1);
    }

    function test_settings_liquidatedOnTheSlowPrice_spreadGuardOff_bandSpeedTable_everyCurve() public {
        _slowPriceRow(GUARD_OFF, 1, "spread guard off, band of 1 second", 4);
        _slowPriceRow(GUARD_OFF, MAX_DECAY, "spread guard off, band of one hour", 4);
    }

    function testFuzz_settings_liquidatedOnTheSlowPrice_anyToleranceAnyBandSpeed(
        uint256 seed,
        bool isToken0,
        uint256 draw
    ) public {
        knobs = _drawnBand(_defaultFees(PENALTY), draw);
        _fuzzCensus("SLOW_PRICE", _liquidationWaitsForTheSlowPrice(_seededShape(seed), isToken0));
    }

    function test_settings_collateralIsTheTickPriceTimesOnePlusThePenalty_penaltyTable_everyCurve() public {
        _everySideAt(_collateralFollowsThePenalty, _none(), _none(), "collateral against the penalty", true, 10);
    }

    function test_settings_collateralFollowsTheTickPrice_penaltyTable_everyCurve() public {
        _everySideAt(
            _collateralFollowsTheTickPrice,
            _kFees(1, 1, 0),
            _none(),
            "collateral follows the tick, penalty 0.01%",
            true,
            4
        );
        _everySideAt(
            _collateralFollowsTheTickPrice,
            _defaultFees(501),
            _none(),
            "collateral follows the tick, penalty 5.01%",
            true,
            4
        );
        _everySideAt(
            _collateralFollowsTheTickPrice,
            _defaultFees(MAX_PENALTY),
            _none(),
            "collateral follows the tick, penalty 40%",
            true,
            10
        );
    }

    function testFuzz_settings_collateralIsTheTickPriceTimesOnePlusThePenalty_anyPenalty(
        uint256 seed,
        bool isToken0,
        uint256 draw
    ) public {
        probePenaltyBps = uint16(bound(draw, 1, MAX_PENALTY));
        _fuzzCensus("COLLATERAL_PENALTY", _collateralFollowsThePenalty(_seededShape(seed), isToken0));
    }

    function testFuzz_settings_collateralFollowsTheTickPrice_anyPenaltyAnySwapFee(
        uint256 seed,
        bool isToken0,
        uint256 draw
    ) public {
        knobs = _drawnFees(draw);
        _fuzzCensus("COLLATERAL_TICK", _collateralFollowsTheTickPrice(_seededShape(seed), isToken0));
    }

    function test_settings_aMovedLoanIsRepricedAtThePenaltyOfTheMoment_everyCurve() public {
        (shiftPenaltyBps, shiftAway) = (MAX_PENALTY, true);
        _everySideAt(
            _movedLoanIsRepriced, _defaultFees(PENALTY), _none(), "penalty raised to 40%, then one tick away", true, 6
        );
        (shiftPenaltyBps, shiftAway) = (MAX_PENALTY, false);
        _everySideAt(
            _movedLoanIsRepriced, _defaultFees(PENALTY), _none(), "penalty raised to 40%, then one tick closer", true, 6
        );
        (shiftPenaltyBps, shiftAway) = (501, true);
        _everySideAt(
            _movedLoanIsRepriced, _defaultFees(PENALTY), _none(), "penalty cut to 5.01%, then one tick away", true, 6
        );
        (shiftPenaltyBps, shiftAway) = (501, false);
        _everySideAt(
            _movedLoanIsRepriced, _defaultFees(PENALTY), _none(), "penalty cut to 5.01%, then one tick closer", true, 1
        );
        (shiftPenaltyBps, shiftAway) = (PENALTY, false);
        _everySideAt(
            _movedLoanIsRepriced, _defaultFees(PENALTY), _none(), "penalty left at 15%, then one tick closer", true, 6
        );
    }

    function testFuzz_settings_aMovedLoanIsRepricedAtThePenaltyOfTheMoment_anyPenaltyBeforeAndAfter(
        uint256 seed,
        bool isToken0,
        uint256 draw,
        bool away
    ) public {
        knobs = _kFees(uint16(bound(draw, 1, MAX_PENALTY)), 1, 0);
        (shiftPenaltyBps, shiftAway) = (uint16(bound(draw >> 16, 1, MAX_PENALTY)), away);
        _fuzzCensus("REPRICED", _movedLoanIsRepriced(_seededShape(seed), isToken0));
    }

    function test_settings_interest_rateCurveTable_everyCurve() public {
        _everySideAt(
            _interestBringsTheLiquidationCloser,
            _kInterest(_none(), 150_000, 9000, 0, 0, 0),
            _none(),
            "interest, rate 0",
            true,
            10
        );
        _everySideAt(
            _interestBringsTheLiquidationCloser,
            _kInterest(_none(), 900_000, uint16(BPS - 1), FactoryConstants.MAX_INTEREST_RATE_BPS, 0, 0),
            _none(),
            "interest, flat rate 1000% a year, protocol share 90%",
            true,
            10
        );
        _everySideAt(
            _interestBringsTheLiquidationCloser,
            _kInterest(_none(), 0, 1, 50_000, 30_000, 20_000),
            _none(),
            "interest, base rate above the slopes, optimal point 0.01%, protocol share 0",
            true,
            10
        );
        _everySideAt(
            _interestBringsTheLiquidationCloser,
            _kInterest(_none(), 150_000, 5000, 0, 0, FactoryConstants.MAX_INTEREST_RATE_BPS),
            _none(),
            "interest, nothing under the optimal point 50%, 1000% above it",
            true,
            10
        );
    }

    function test_settings_interest_rateCurveChangedAfterTheOpening_everyCurve() public {
        _everySideAt(
            _rateChangeAppliesFromTheNextSecond,
            _none(),
            _kInterest(_none(), 900_000, uint16(BPS - 1), FactoryConstants.MAX_INTEREST_RATE_BPS, 0, 0),
            "interest, default curve then flat 1000% a year",
            true,
            6
        );
        _everySideAt(
            _rateChangeAppliesFromTheNextSecond,
            _none(),
            _kInterest(_none(), 150_000, 9000, 0, 0, 0),
            "interest, default curve then rate 0",
            true,
            6
        );
        _everySideAt(
            _rateChangeAppliesFromTheNextSecond,
            _kInterest(_none(), 150_000, 9000, 30_000, 0, 0),
            _kInterest(_none(), 150_000, 9000, 1000, 0, 0),
            "interest, flat 300% a year then flat 10%",
            true,
            6
        );
    }

    function testFuzz_settings_interest_anyRateCurveAnyProtocolShare(uint256 seed, bool isToken0, uint256 draw) public {
        knobs = _drawnInterest(draw);
        _fuzzCensus("INTEREST", _interestBringsTheLiquidationCloser(_seededShape(seed), isToken0));
    }

    function testFuzz_settings_interest_anyRateCurveChangedAfterTheOpening(
        uint256 seed,
        bool isToken0,
        uint256 draw,
        uint256 later
    ) public {
        knobs = _drawnInterest(draw);
        lateKnobs = _drawnInterest(later);
        _fuzzCensus("INTEREST_CHANGED", _rateChangeAppliesFromTheNextSecond(_seededShape(seed), isToken0));
    }

    function test_settings_tickAndGroupLimits_limitsTable_everyCurve() public {
        _everySideAt(
            _tickAndGroupLimits,
            _kLimits(_none(), MAX_PER_TICK, MAX_PER_RANGE, 0),
            _none(),
            "tick and group limits at their maximum, 2000% and 1000%",
            true,
            1
        );
        _everySideAt(
            _tickAndGroupLimits,
            _kLimits(_none(), 300, MAX_PER_RANGE, 0),
            _none(),
            "tick limit 3% far under the group limit 1000%",
            true,
            4
        );
        _everySideAt(
            _tickAndGroupLimits,
            _kLimits(_none(), MAX_PER_TICK, 500, 0),
            _none(),
            "group limit 5% under the tick limit 2000%",
            true,
            4
        );
        _everySideAt(_tickAndGroupLimits, _kLimits(_none(), 0, MAX_PER_RANGE, 0), _none(), "tick limit 0", true, 16);
        _everySideAt(_tickAndGroupLimits, _kLimits(_none(), MAX_PER_TICK, 0, 0), _none(), "group limit 0", true, 16);
    }

    function test_settings_tickAndGroupLimits_groupSizeTable_everyCurve() public {
        _everySideAt(
            _tickAndGroupLimits,
            _kLimits(
                _none(), DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, 1
            ),
            _none(),
            "default limits, group of 1 tick",
            true,
            4
        );
        _everySideAt(
            _tickAndGroupLimits,
            _kLimits(_none(), MAX_PER_TICK, MAX_PER_RANGE, 1),
            _none(),
            "largest limits, group of 1 tick",
            true,
            4
        );
        _everySideAt(
            _tickAndGroupLimits,
            _kLimits(
                _none(), DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, 3
            ),
            _none(),
            "default limits, group of 3 ticks",
            true,
            4
        );
        _everySideAt(
            _tickAndGroupLimits,
            _kLimits(
                _none(),
                DefaultPairConfig.MAX_BORROW_PER_TICK_BPS,
                DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS,
                TickMath.MAX_RANGE_SIZE
            ),
            _none(),
            "default limits, group of 255 ticks",
            true,
            0
        );
    }

    function testFuzz_settings_tickAndGroupLimits_anyLimitsAnyGroupSize(uint256 seed, bool isToken0, uint256 draw)
        public
    {
        knobs = _drawnLimits(_none(), draw);
        _fuzzCensus("LIMITS", _tickAndGroupLimits(_seededShape(seed), isToken0));
    }

    function test_settings_limitsRiseWithTheLends_ratiosTable_everyCurve() public {
        _everySideAt(_limitsRiseWithTheLends, _none(), _none(), "limits rise with the lends, default ratios", true, 10);
        _everySideAt(
            _limitsRiseWithTheLends,
            _kRatios(_none(), uint16(BPS - 1), uint16(BPS), MAX_LEND_FACTOR, 0),
            _none(),
            "limits rise with the lends, every ratio at its maximum",
            true,
            10
        );
        _everySideAt(
            _limitsRiseWithTheLends,
            _kRatios(_none(), 1, uint16(BPS), uint32(BPS), 0),
            _none(),
            "limits rise with the lends, reserves' ratio 0.01%",
            true,
            10
        );
        _everySideAt(
            _limitsRiseWithTheLends,
            _kRatios(_none(), 9000, 5000, 2 * uint32(BPS), 0),
            _none(),
            "limits rise with the lends, reserves' ratio above the lends' ratio",
            true,
            10
        );
    }

    function test_settings_limitsRiseWithTheLends_ratiosAtTheirLowestTable_everyCurve() public {
        _everySideAt(
            _limitsRiseWithTheLends,
            _kRatios(_none(), 8500, 0, uint32(BPS), 0),
            _none(),
            "limits rise with the lends, lends' ratio 0",
            true,
            10
        );
        _everySideAt(
            _limitsRiseWithTheLends,
            _kRatios(_none(), 8500, 9000, 50, 0),
            _none(),
            "limits rise with the lends, lend factor 0.5%",
            true,
            10
        );
        _everySideAt(
            _limitsRiseWithTheLends,
            _kRatios(_none(), 0, 9000, uint32(BPS), 0),
            _none(),
            "limits rise with the lends, reserves' ratio 0",
            true,
            0
        );
    }

    function testFuzz_settings_limitsRiseWithTheLends_anyRatios(uint256 seed, bool isToken0, uint256 draw) public {
        knobs = _drawnRatios(draw, 0, 0);
        knobs.lendShareBps = 0;
        _fuzzCensus("LIMITS_AND_LENDS", _limitsRiseWithTheLends(_seededShape(seed), isToken0));
    }

    function test_settings_limitsAreTheDepthTimesTheirSetting_limitsAndGroupSizeTable_everyCurve() public {
        _everySideAt(
            _limitsFollowTheirSettings,
            _kLimits(_none(), MAX_PER_TICK, MAX_PER_RANGE, 0),
            _none(),
            "limits computed, largest limits 2000% and 1000%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings, _kLimits(_none(), 1, 1, 0), _none(), "limits computed, limits 0.01%", true, 18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kLimits(_none(), 300, MAX_PER_RANGE, 0),
            _none(),
            "limits computed, tick limit 3% under the group limit 1000%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kLimits(_none(), MAX_PER_TICK, 500, 0),
            _none(),
            "limits computed, group limit 5% under the tick limit 2000%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kLimits(
                _none(), DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, 1
            ),
            _none(),
            "limits computed, group of 1 tick",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kLimits(
                _none(),
                DefaultPairConfig.MAX_BORROW_PER_TICK_BPS,
                DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS,
                TickMath.MAX_RANGE_SIZE
            ),
            _none(),
            "limits computed, group of 255 ticks",
            true,
            15
        );
    }

    function test_settings_lendsMultiplyTheLimits_reservesRatioTable_everyCurve() public {
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 1, uint16(BPS), uint32(BPS), 0),
            _none(),
            "limits computed, reserves' ratio 0.01%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 100, 9000, uint32(BPS), 0),
            _none(),
            "limits computed, reserves' ratio 1%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 1000, 9000, uint32(BPS), 0),
            _none(),
            "limits computed, reserves' ratio 10%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), uint16(BPS - 1), uint16(BPS), uint32(BPS), 0),
            _none(),
            "limits computed, reserves' ratio 99.99%, lends' ratio 100%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 0, 9000, uint32(BPS), 0),
            _none(),
            "limits computed, reserves' ratio 0",
            true,
            20
        );
    }

    function test_settings_lendsMultiplyTheLimits_lendsRatioAndLendFactorTable_everyCurve() public {
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 8500, 0, uint32(BPS), 0),
            _none(),
            "limits computed, lends' ratio 0",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 8500, 1, uint32(BPS), 0),
            _none(),
            "limits computed, lends' ratio 0.01%",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 8500, 9000, 0, 0),
            _none(),
            "limits computed, lend factor 0",
            true,
            18
        );
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 8500, 9000, 50, 0),
            _none(),
            "limits computed, lend factor 0.5%",
            true,
            18
        );
        limitLendShareBps = 300;
        _everySideAt(
            _limitsFollowTheirSettings,
            _kRatios(_none(), 8500, uint16(BPS), MAX_LEND_FACTOR, 0),
            _none(),
            "limits computed, lend factor 100 times, three times the reserve lent",
            true,
            18
        );
        limitLendShareBps = 10_000;
    }

    function testFuzz_settings_limitsAreTheDepthTimesTheirSetting_timesTheLends_anyLimitsAnyRatios(
        uint256 seed,
        bool isToken0,
        uint256 draw,
        uint256 more
    ) public {
        knobs = _drawnLimits(_drawnRatios(draw, 0, 0), more);
        knobs.lendShareBps = 0;
        limitLendShareBps = uint16(bound(more >> 96, 1, BPS));
        limitTickWad = bound(more >> 128, 0, 0.6e18);
        _fuzzCensus("LIMITS_COMPUTED", _limitsFollowTheirSettings(_seededShape(seed), isToken0));
    }

    function test_settings_rateFollowsTheBorrowedOverTheBorrowable_ratiosTable_everyCurve() public {
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kRatios(_none(), 1000, 9000, uint32(BPS), uint16(BPS)),
            _none(),
            "rate, reserves' ratio 10%, lends' ratio 90%, the reserve lent",
            true,
            20
        );
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kRatios(_none(), 0, uint16(BPS), uint32(BPS), uint16(BPS)),
            _none(),
            "rate, reserves' ratio 0, lends' ratio 100%, lend budget full",
            true,
            19
        );
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kRatios(_none(), uint16(BPS - 1), uint16(BPS), MAX_LEND_FACTOR, 100),
            _none(),
            "rate, reserves' ratio 99.99%, lends' ratio 100%, lend factor 100 times",
            true,
            19
        );
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kRatios(_none(), 1, uint16(BPS), uint32(BPS), uint16(BPS)),
            _none(),
            "rate, reserves' ratio 0.01%, lend budget full",
            true,
            20
        );
    }

    function test_settings_rateFollowsTheBorrowedOverTheBorrowable_ratiosAtTheirLowestTable_everyCurve() public {
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kRatios(_none(), 8500, 0, uint32(BPS), uint16(BPS)),
            _none(),
            "rate, lends' ratio 0 with a full lend budget",
            true,
            19
        );
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kRatios(_none(), 5000, 9000, 0, 0),
            _none(),
            "rate, lend factor 0",
            true,
            19
        );
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kRatios(_none(), 0, 0, 0, 0),
            _none(),
            "rate, every ratio at zero",
            true,
            20
        );
    }

    function test_settings_rateFollowsTheBorrowedOverTheBorrowable_rateCurveTable_everyCurve() public {
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kInterest(_kRatios(_none(), 1000, 9000, uint32(BPS), uint16(BPS)), 0, 1, 50_000, 30_000, 20_000),
            _none(),
            "rate, base rate above the slopes, optimal point 0.01%",
            true,
            20
        );
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kInterest(
                _kRatios(_none(), 1000, 9000, uint32(BPS), uint16(BPS)),
                150_000,
                5000,
                0,
                0,
                FactoryConstants.MAX_INTEREST_RATE_BPS
            ),
            _none(),
            "rate, nothing under the optimal point 50%, 1000% above it",
            true,
            20
        );
        _everySideAt(
            _rateFollowsBorrowedOverBorrowable,
            _kInterest(
                _kRatios(_none(), 1000, 9000, uint32(BPS), uint16(BPS)),
                900_000,
                uint16(BPS - 1),
                FactoryConstants.MAX_INTEREST_RATE_BPS,
                0,
                0
            ),
            _none(),
            "rate, flat 1000% a year",
            true,
            20
        );
    }

    function testFuzz_settings_rateFollowsTheBorrowedOverTheBorrowable_anyRatiosAnyRateCurve(
        uint256 seed,
        bool isToken0,
        uint256 draw,
        uint256 more
    ) public {
        Knobs memory rates = _drawnInterest(more);
        knobs = _kInterest(
            _drawnRatios(draw, 0, 0),
            rates.interestCutPips,
            rates.optimalPointBps,
            rates.rateBaseBps,
            rates.rateOptimalBps,
            rates.rateAddBps
        );
        _fuzzCensus("RATE", _rateFollowsBorrowedOverBorrowable(_seededShape(seed), isToken0));
    }

    function test_settings_oneRatePerToken_ratioAndRateCurveTable_everyCurve() public {
        (carriedRatioBps, carriedShareBps) = (100, 10_000);
        _everySideAt(
            _oneRateWhicheverPartCarriesTheDebt,
            _none(),
            _none(),
            "one rate, ratio 1%, the whole borrowable borrowed",
            true,
            17
        );
        (carriedRatioBps, carriedShareBps) = (uint16(BPS - 1), 3000);
        _everySideAt(
            _oneRateWhicheverPartCarriesTheDebt,
            _none(),
            _none(),
            "one rate, ratio 99.99%, three tenths of the borrowable borrowed",
            true,
            17
        );
        (carriedRatioBps, carriedShareBps) = (8500, 9500);
        _everySideAt(
            _oneRateWhicheverPartCarriesTheDebt,
            _kInterest(_none(), 900_000, 5000, 1000, 4000, 95_000),
            _none(),
            "one rate, ratio 85%, past the optimal point 50% of a steep curve, protocol share 90%",
            true,
            17
        );
        (carriedRatioBps, carriedShareBps) = (5000, 6000);
    }

    function testFuzz_settings_oneRatePerToken_anyRatioAnyRateCurve(
        uint256 seed,
        bool isToken0,
        uint256 draw,
        uint256 more
    ) public {
        knobs = _drawnInterest(more);
        carriedRatioBps = uint16(bound(draw, 2, BPS - 1));
        carriedShareBps = uint16(bound(draw >> 16, 100, BPS));
        _fuzzCensus("ONE_RATE", _oneRateWhicheverPartCarriesTheDebt(_seededShape(seed), isToken0));
    }

    function _groupSpreadRow(uint24 tier, uint16 size) internal returns (uint256 ran_, uint256 worst_) {
        uint256[3] memory curves = [uint256(0), 4, 7];
        for (uint256 c; c < 3; ++c) {
            for (uint256 d; d < 2; ++d) {
                Shape memory s = Shape({ tier: tier, curve: curves[c], fee: STATIC_FEE, decimals0: 18, decimals1: 6 });
                knobs = _kLimits(
                    _none(),
                    DefaultPairConfig.MAX_BORROW_PER_TICK_BPS,
                    DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS,
                    size
                );
                worstGroupSpread = 0;
                why = "";
                uint256 root = vm.snapshotState();
                bool ok = _groupNeverAboveItsHighestReading(s, d == 0);
                (uint256 worst, bool refused, string memory reason) = (worstGroupSpread, knobsRefused, why);
                uint256 overItsWidth = worstGroupSpreadOverItsWidth;
                vm.revertToState(root);
                worstGroupSpreadOverItsWidth = overItsWidth;
                assertFalse(refused, "the factory takes the group size");
                console2.log(
                    string.concat(ok ? "RAN|" : "SKIPPED|", "group spread|", _sideName(s, d == 0), "|", reason), size
                );
                if (!ok) continue;
                ++ran_;
                if (worst > worst_) worst_ = worst;
            }
        }
        delete knobs;
    }

    function _measuredGroupSpreads() internal pure returns (uint32[4][6] memory worst_) {
        worst_ = [
            [uint32(30_951_538), 7_128_017, 2_694_667, 866_702],
            [uint32(1_355_703), 1_437_910, 684_419, 182_597],
            [uint32(357_300), 350_916, 129_578, 25_284],
            [uint32(481_425), 168_660, 80_027, 11_750],
            [uint32(36_286), 23_529, 18_352, 11_677],
            [uint32(29_400), 9031, 5890, 1368]
        ];
    }

    function test_settings_groupLimitReadFromEachOfItsTicks_everyTierAndGroupSize() public {
        uint24[6] memory tiers = [uint24(17), 100, 500, 1000, 3000, 10_000];
        uint16[4] memory sizes = [uint16(2), 10, 40, 255];
        uint32[4][6] memory measured = _measuredGroupSpreads();
        for (uint256 t; t < 6; ++t) {
            for (uint256 z; z < 4; ++z) {
                (uint256 ran, uint256 worst) = _groupSpreadRow(tiers[t], sizes[z]);
                assertEq(ran, t == 5 && z == 3 ? 4 : 6, "the row runs on the sides measured");
                assertEq(worst, measured[t][z], "the largest gap between two readings of one group, in 1e-12");
                console2.log(
                    string.concat(
                        "GROUP-SPREAD-ROW|tier ",
                        _n(tiers[t]),
                        "|group of ",
                        _n(sizes[z]),
                        " ticks|sides run, worst spread in 1e-12 of the lowest reading"
                    ),
                    ran,
                    worst
                );
            }
        }
        console2.log("GROUP-SPREAD-WORST|spread times the group's width, in 1e-21", worstGroupSpreadOverItsWidth);
        assertEq(
            worstGroupSpreadOverItsWidth,
            8_919_665_612_473,
            "the largest gap times the group's width: 8.9 billionths, far inside the 4 millionths the model trims"
        );
    }

    function test_settings_groupLimitReadFromEachOfItsTicks_measured_everyCurve() public {
        for (uint256 d; d < 2; ++d) {
            uint256 root = vm.snapshotState();
            why = "";
            bool ok = _groupNeverAboveItsHighestReading(_toleranceShape(), d == 0);
            console2.log(
                string.concat(
                    ok ? "RAN|" : "SKIPPED|",
                    "group limit read from each tick, the shape of the first run's red|",
                    _sideName(_toleranceShape(), d == 0),
                    "|",
                    why
                )
            );
            vm.revertToState(root);
        }
        _everySideAt(
            _groupNeverAboveItsHighestReading, _none(), _none(), "group limit read from each of its ticks", true, 4
        );
        _everySideAt(
            _groupNeverAboveItsHighestReading,
            _kLimits(_none(), MAX_PER_TICK, 500, 0),
            _none(),
            "group limit read from each of its ticks, group limit 5% under the tick limit 2000%",
            true,
            1
        );
    }

    function test_settings_tickLimitAgainstTheReservesRatio_measured_threeCurves() public {
        uint16[7] memory ratios = [uint16(0), 1, 100, 1000, 5000, 8500, uint16(BPS - 1)];
        for (uint256 i; i < ratios.length; ++i) {
            _everySideAt(
                _oneTickTakes,
                _kRatios(_none(), ratios[i], 9000, uint32(BPS), uint16(BPS)),
                _none(),
                string.concat("one tick, full lend budget, reserves' ratio bps ", vm.toString(uint256(ratios[i]))),
                false,
                0
            );
        }
    }

    function test_settings_openingFee_feeTable_everyCurve() public {
        _everySideAt(_openingFeeGoesToTheProtocol, _kLoanFee(_none(), 0, 0), _none(), "opening fee 0", true, 10);
        _everySideAt(_openingFeeGoesToTheProtocol, _kLoanFee(_none(), 1, 1), _none(), "opening fee 0.0001%", true, 10);
        _everySideAt(
            _openingFeeGoesToTheProtocol,
            _kLoanFee(_none(), MAX_LOAN_FEE, MAX_LOAN_FEE),
            _none(),
            "opening fee 10%, the largest",
            true,
            10
        );
    }

    function test_settings_openingFee_differentOnEachToken_everyCurve() public {
        _everySideAt(
            _openingFeeGoesToTheProtocol,
            _kLoanFee(_none(), MAX_LOAN_FEE, 0),
            _none(),
            "opening fee 10% on token0 loans and 0 on token1 loans",
            true,
            10
        );
        _everySideAt(
            _openingFeeGoesToTheProtocol,
            _kLoanFee(_none(), 0, MAX_LOAN_FEE),
            _none(),
            "opening fee 0 on token0 loans and 10% on token1 loans",
            true,
            10
        );
    }

    function testFuzz_settings_openingFee_anyFeeOnEachToken(uint256 seed, bool isToken0, uint256 draw) public {
        knobs = _kLoanFee(_none(), uint24(bound(draw, 0, MAX_LOAN_FEE)), uint24(bound(draw >> 32, 0, MAX_LOAN_FEE)));
        _fuzzCensus("OPENING_FEE", _openingFeeGoesToTheProtocol(_seededShape(seed), isToken0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_settings_whatBorrowingEverythingBlocks_openingFeeTable_threeCurves() public {
        _everySideAt(
            _blockingAtDefaultLimits,
            _kLoanFee(_none(), 0, 0),
            _none(),
            "blocking, default limits, opening fee 0",
            false,
            1
        );
        _everySideAt(
            _blockingAtDefaultLimits,
            _kLoanFee(_none(), MAX_LOAN_FEE, MAX_LOAN_FEE),
            _none(),
            "blocking, default limits, opening fee 10%",
            false,
            1
        );
        _everySideAt(
            _blockingAtLargestLimits,
            _kLoanFee(_none(), 0, 0),
            _none(),
            "blocking, largest limits, opening fee 0",
            false,
            1
        );
        _everySideAt(
            _blockingAtLargestLimits,
            _kLoanFee(_none(), MAX_LOAN_FEE, MAX_LOAN_FEE),
            _none(),
            "blocking, largest limits, opening fee 10%",
            false,
            1
        );
    }

    function test_settings_leverageSwapIsAPlainSwap_swapFeeTable_threeCurves() public {
        _everySideAt(
            _leverageSwapIsAPlainSwap, _kFees(PENALTY, 1, 0), _none(), "leverage swap, swap fee 0.0001%", false, 1
        );
        _everySideAt(
            _leverageSwapIsAPlainSwap,
            _kFees(PENALTY, 1, 149_998),
            _none(),
            "leverage swap, protocol swap fee above the LP fee",
            false,
            1
        );
        _everySideAt(
            _leverageSwapIsAPlainSwap,
            _kFees(MAX_PENALTY, 200_000, 50_000),
            _none(),
            "leverage swap, swap fee 25% under a penalty of 40%",
            false,
            1
        );
        _everySideAt(
            _leverageSwapIsAPlainSwap,
            _kFees(MAX_PENALTY, 300_000, 99_999),
            _none(),
            "leverage swap, swap fee 39.9999% under a penalty of 40%",
            false,
            0
        );
        _everySideAt(
            _leverageSwapIsAPlainSwap,
            _kDynamic(_kFees(MAX_PENALTY, 1, 0), 399_999, 23e14),
            _none(),
            "leverage swap, dynamic swap fee up to 39.9999%",
            false,
            0
        );
        _everySideAt(
            _leverageSwapIsAPlainSwap,
            _kUtilization(_defaultFees(PENALTY), 99_999),
            _none(),
            "leverage swap, 5% swap fee plus a 9.9999% surcharge",
            false,
            1
        );
        _everySideAt(
            _leverageSwapIsAPlainSwap,
            _kBand(_defaultFees(PENALTY), TOLERANCE, DECAY),
            _none(),
            "leverage swap, spread guard 10%",
            false,
            1
        );
    }

    function testFuzz_settings_leverageSwapIsAPlainSwap_anyPenaltyAnySwapFee(uint256 seed, bool isToken0, uint256 draw)
        public
    {
        knobs = _drawnFees(draw);
        _fuzzCensus("LEVERAGE_SWAP", _leverageSwapIsAPlainSwap(_seededShape(seed), isToken0));
    }

    function test_settings_marginBothWays_penaltyAndOpeningFeeTable_everyCurve() public {
        _everySideAt(_marginMovesBothWays, _defaultFees(501), _none(), "margin both ways, penalty 5.01%", true, 4);
        _everySideAt(
            _marginMovesBothWays, _defaultFees(MAX_PENALTY), _none(), "margin both ways, penalty 40%", true, 10
        );
        _everySideAt(
            _marginMovesBothWays,
            _kLoanFee(_none(), MAX_LOAN_FEE, MAX_LOAN_FEE),
            _none(),
            "margin both ways, opening fee 10%",
            true,
            10
        );
        _everySideAt(
            _marginMovesBothWays, _kLoanFee(_none(), 0, 0), _none(), "margin both ways, opening fee 0", true, 10
        );
        _everySideAt(
            _marginMovesBothWays,
            _kInterest(_none(), 900_000, uint16(BPS - 1), FactoryConstants.MAX_INTEREST_RATE_BPS, 0, 0),
            _none(),
            "margin both ways, flat rate 1000% a year",
            true,
            4
        );
    }

    function testFuzz_settings_marginBothWays_anyPenaltyAnyOpeningFee(uint256 seed, bool isToken0, uint256 draw)
        public
    {
        knobs = _kLoanFee(
            _kFees(uint16(bound(draw, 1, MAX_PENALTY)), 1, 0),
            uint24(bound(draw >> 16, 0, MAX_LOAN_FEE)),
            uint24(bound(draw >> 48, 0, MAX_LOAN_FEE))
        );
        _fuzzCensus("MARGIN_BOTH_WAYS", _marginMovesBothWays(_seededShape(seed), isToken0));
    }

    function test_settings_movingCloser_tickBufferTable_everyCurve() public {
        _everySideAt(
            _movingCloserObeysANewLoansLimits, _kBuffer(_none(), 0), _none(), "moving closer, tick buffer 0", true, 1
        );
        _everySideAt(
            _movingCloserObeysANewLoansLimits, _kBuffer(_none(), 12), _none(), "moving closer, tick buffer 12", true, 1
        );
    }

    function test_settings_movingCloser_limitsTable_everyCurve() public {
        _everySideAt(
            _movingCloserObeysANewLoansLimits,
            _kLimits(_none(), MAX_PER_TICK, MAX_PER_RANGE, 0),
            _none(),
            "moving closer, largest limits",
            true,
            1
        );
        _everySideAt(
            _movingCloserObeysANewLoansLimits,
            _kLimits(_none(), 300, MAX_PER_RANGE, 0),
            _none(),
            "moving closer, tick limit 3% under the group limit 1000%",
            true,
            1
        );
        _everySideAt(
            _movingCloserObeysANewLoansLimits,
            _kLimits(_none(), MAX_PER_TICK, 500, 0),
            _none(),
            "moving closer, group limit 5% under the tick limit 2000%",
            true,
            1
        );
    }

    function test_settings_movingCloser_groupSizeTable_everyCurve() public {
        _everySideAt(
            _movingCloserObeysANewLoansLimits,
            _kLimits(
                _none(), DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, 1
            ),
            _none(),
            "moving closer, group of 1 tick",
            true,
            1
        );
        _everySideAt(
            _movingCloserObeysANewLoansLimits,
            _kLimits(
                _none(), DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, 3
            ),
            _none(),
            "moving closer, group of 3 ticks",
            true,
            1
        );
    }

    function testFuzz_settings_movingCloser_anyBufferAnyLimitsAnyGroupSize(uint256 seed, bool isToken0, uint256 draw)
        public
    {
        knobs = _kBuffer(_drawnLimits(_none(), draw), int16(uint16(bound(draw >> 96, 0, 24))));
        _fuzzCensus("MOVING_CLOSER", _movingCloserObeysANewLoansLimits(_seededShape(seed), isToken0));
    }

    function test_settings_minimumLoanRaisedAfterTheOpening_everyCurve() public {
        _everySideAt(
            _minimumRaisedAfterTheOpening, _none(), _none(), "minimum loan raised above the open loan", true, 10
        );
        raisedMinimum = type(uint128).max;
        _everySideAt(
            _minimumRaisedAfterTheOpening, _none(), _none(), "minimum loan raised to the largest value", true, 10
        );
        raisedMinimum = 0;
    }

    function testFuzz_settings_minimumLoanRaisedAfterTheOpening_anyMinimum(uint256 seed, bool isToken0, uint256 draw)
        public
    {
        raisedMinimum = draw % 2 == 0 ? uint256(1) << bound(draw >> 8, 0, 127) : bound(draw >> 8, 1, type(uint128).max);
        _fuzzCensus("MINIMUM_LOAN", _minimumRaisedAfterTheOpening(_seededShape(seed), isToken0));
    }

    function test_settings_sameResults_openingFeeTable_everyCurve() public {
        _everySideAt(
            _batchBooksItsSingleLoans,
            _kLoanFee(_none(), MAX_LOAN_FEE, MAX_LOAN_FEE),
            _none(),
            "batch against singles, opening fee 10%",
            true,
            10
        );
        _everySideAt(
            _moveAgainstCloseAndReopen, _kLoanFee(_none(), 0, 0), _none(), "move against reopen, opening fee 0", true, 4
        );
        _everySideAt(
            _moveAgainstCloseAndReopen,
            _kLoanFee(_defaultFees(MAX_PENALTY), MAX_LOAN_FEE, MAX_LOAN_FEE),
            _none(),
            "move against reopen, penalty 40%, opening fee 10%",
            true,
            4
        );
    }
}

contract HumanSpecBorrowInvariantHandler {
    HumanSpecBorrowInvariantBase internal immutable suite;

    constructor(HumanSpecBorrowInvariantBase suite_) {
        suite = suite_;
    }

    function borrow(uint256 seed) external {
        suite.actBorrow(seed);
    }

    function borrowBatch(uint256 seed) external {
        suite.actBorrowBatch(seed);
    }

    function move(uint256 seed) external {
        suite.actMove(seed);
    }

    function repay(uint256 seed) external {
        suite.actRepay(seed);
    }

    function toggleCollateralLend(uint256 seed) external {
        suite.actToggle(seed);
    }

    function supply(uint256 seed) external {
        suite.actSupply(seed);
    }

    function swap(uint256 seed) external {
        suite.actSwap(seed);
    }

    function wait(uint256 seed) external {
        suite.actWait(seed);
    }
}

contract HumanSpecBorrowSettingsInvariantHandler is HumanSpecBorrowInvariantHandler {
    constructor(HumanSpecBorrowInvariantBase suite_) HumanSpecBorrowInvariantHandler(suite_) { }

    function settings(uint256 seed) external {
        suite.actSettings(seed);
    }
}

abstract contract HumanSpecBorrowInvariantBase is HumanSpecBorrowFixture {
    HumanSpecBorrowInvariantHandler internal handler;
    LoanId[] internal opened;
    uint256 public loansOpened;
    uint256 public loansMoved;
    uint256 public loansBelowTheirSwap;
    uint256 public admissionsAboveTheBorrowable;
    uint256 public loansInsideTheBuffer;
    uint256 public blocksWithTheSpotOutsideTheBand;
    uint256 public settingsChanged;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function _newHandler() internal virtual returns (HumanSpecBorrowInvariantHandler handler_) {
        handler_ = new HumanSpecBorrowInvariantHandler(this);
    }

    function setUp() public override {
        super.setUp();
        _open(_invariantShape(), true, true);
        handler = _newHandler();
        targetContract(address(handler));
    }

    function actSettings(uint256 seed) external {
        if (_changeOneSetting(seed % 11, seed >> 8)) ++settingsChanged;
    }

    function _changeOneSetting(uint256 pick, uint256 x) internal returns (bool changed_) {
        IUniPoolPair[] memory list = _pairList();
        if (pick == 0) return _changePenalty(x);
        if (pick == 1) return _changeSwapFees(x);
        if (pick == 2) return _setBuffer(int16(uint16(bound(x >> 8, 0, x % 4 == 0 ? 32_767 : 40))));
        if (pick == 3) {
            try factory.setMaxBorrowPerTickAndRange(
                uint32(bound(x, 0, FactoryConstants.MAX_BORROW_PER_TICK_BPS)),
                uint32(bound(x >> 32, 0, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS)),
                list
            ) {
                changed_ = true;
            } catch { }
        }
        if (pick == 4) return _setRangeSize(uint16(bound(x, 1, TickMath.MAX_RANGE_SIZE)));
        if (pick == 5) {
            try factory.setBorrowLimitBps(uint16(bound(x, 0, BPS - 1)), list) {
                changed_ = true;
            } catch { }
        }
        if (pick == 6) {
            try factory.setLendBorrowBps(uint16(bound(x, 0, BPS)), list) {
                changed_ = true;
            } catch { }
        }
        if (pick == 7) {
            try factory.setLendFactor(uint32(bound(x, 0, PairConstants.MAX_LEND_FACTOR_BPS)), _bothTokens()) {
                changed_ = true;
            } catch { }
        }
        if (pick == 8) {
            try factory.setProtocolLoanFeePips(
                uint24(bound(x, 0, FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS)), _bothTokens()
            ) {
                changed_ = true;
            } catch { }
        }
        if (pick == 9) {
            try factory.setPriceDecay(uint64(bound(x, 1, FactoryConstants.MAX_PRICE_DECAY)), list) {
                changed_ = true;
            } catch { }
        }
        if (pick == 10) return _changeMinimum(x);
    }

    function _changePenalty(uint256 x) internal returns (bool changed_) {
        (uint24 lp, uint24 protocol,) = _p().getFeesPips();
        uint256 floor = (uint256(lp) + protocol) / 100 + 1;
        try factory.setLiquidationPenaltyBps(
            uint16(bound(x, floor, FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS)), _pairList()
        ) {
            changed_ = true;
        } catch { }
    }

    function _changeSwapFees(uint256 x) internal returns (bool changed_) {
        (,, uint24 burn) = _p().getFeesPips();
        uint256 total = bound(x, 1, uint256(_p().getLiquidationPenaltyBps()) * 100 - 1);
        uint256 lp = bound(x >> 64, 1, total);
        try factory.setFees(uint24(lp), uint24(total - lp), burn, 0, 0, 0, 0, _pairList()) {
            changed_ = true;
        } catch { }
    }

    function _changeMinimum(uint256 x) internal returns (bool changed_) {
        bool isToken0 = x % 2 == 0;
        uint256 minimum = _minAmount(isToken0);
        try factory.setMinTokenAmount(isToken0, uint128(bound(x >> 8, minimum / 4 + 1, 4 * minimum)), _pairList()) {
            changed_ = true;
        } catch { }
    }

    function _afterAdmission(bool isToken0) internal {
        if (_debt(isToken0) > _cap(isToken0)) ++admissionsAboveTheBorrowable;
    }

    function _open1(uint256 seed, bool isToken0, int24 frontier) internal returns (bool ok_) {
        int24 tick = frontier + int24(int256(bound(seed >> 8, 0, 33))) - 3;
        uint256 room = _room(tick, isToken0);
        uint256 minAmount = _minAmount(isToken0);
        uint256 amount = room < minAmount ? minAmount : bound(seed >> 24, minAmount, room);
        (bool quoted, uint256 swapIn) = _quoteIn(isToken0, amount);
        Opened memory o = _borrow(theBorrower, isToken0, amount, tick);
        if (!o.ok) return false;
        opened.push(o.id);
        ++loansOpened;
        if (quoted && o.collateral < swapIn) ++loansBelowTheirSwap;
        if (tick <= frontier) ++loansInsideTheBuffer;
        _afterAdmission(isToken0);
        ok_ = true;
    }

    function actBorrow(uint256 seed) external {
        bool isToken0 = seed % 2 == 0;
        if (_open1(seed, isToken0, _frontier(isToken0))) _check("after the campaign's loan");
    }

    function actBorrowBatch(uint256 seed) external {
        bool isToken0 = seed % 2 == 0;
        int24 frontier = _frontier(isToken0);
        uint256 minAmount = _minAmount(isToken0);
        LoanParams[] memory loans = new LoanParams[](3);
        for (uint256 i; i < 3; ++i) {
            int24 tick = frontier + 1 + int24(int256(bound(seed >> (8 + 16 * i), 0, 30)));
            uint256 room = _room(tick, isToken0) / 4;
            loans[i] = LoanParams({
                amountOut: uint128(room < minAmount ? minAmount : bound(seed >> (60 + 30 * i), minAmount, room)),
                liquidationTick: tick,
                maxCollateralIn: type(uint128).max
            });
        }
        vm.startPrank(theBorrower);
        try pair.borrow(_batch(isToken0, loans, theBorrower, theBorrower)) returns (
            LoanId[] memory ids, uint128, bytes memory batch
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            for (uint256 i; i < ids.length; ++i) {
                opened.push(ids[i]);
            }
            loansOpened += ids.length;
        } catch {
            vm.stopPrank();
            return;
        }
        vm.stopPrank();
        _afterAdmission(isToken0);
        _check("after the campaign's batch");
    }

    function actMove(uint256 seed) external {
        if (opened.length == 0) return;
        LoanId id = opened[seed % opened.length];
        LoanInfo memory loan = _loan(id);
        if (loan.owner != theBorrower || loan.isLent) return;
        int24 frontier = _frontier(loan.isToken0);
        int24 dest = frontier + int24(int256(bound(seed >> 8, 0, 33))) - 3;
        (bool ok,,,) = _move(theBorrower, id, dest);
        if (!ok) return;
        ++loansMoved;
        if (dest < loan.tick) {
            if (dest <= frontier) ++loansInsideTheBuffer;
            _afterAdmission(loan.isToken0);
        }
        _check("after the campaign's move");
    }

    function actRepay(uint256 seed) external {
        if (opened.length == 0) return;
        LoanId id = opened[seed % opened.length];
        LoanInfo memory loan = _loan(id);
        if (loan.owner != theBorrower) return;
        uint256 amount = (seed >> 8) % 3 == 0 ? loan.amount / 2 : loan.amount;
        if (amount == 0) return;
        _repay(theBorrower, id, amount, false);
        _check("after the campaign's repay");
    }

    function actToggle(uint256 seed) external {
        if (opened.length == 0) return;
        LoanId id = opened[seed % opened.length];
        LoanInfo memory loan = _loan(id);
        if (loan.owner != theBorrower) return;
        if (loan.isLent) _unlendCollateral(theBorrower, id);
        else _lendCollateral(theBorrower, id);
        _check("after the campaign's collateral lend");
    }

    function actSupply(uint256 seed) external {
        bool isToken0 = seed % 2 == 0;
        vm.startPrank(theLender);
        if ((seed >> 8) % 2 == 0) {
            uint256 budget = _p().getMaxLendAssets(isToken0);
            if (budget >= _minAmount(isToken0)) {
                try pair.lendAssets(isToken0, uint128(bound(seed >> 16, _minAmount(isToken0), budget)), address(0)) { }
                    catch { }
            }
        } else {
            uint256 most = _p().getMaxUnlendAssets(theLender, isToken0);
            if (most != 0) {
                try pair.unlendAssets(isToken0, uint128(bound(seed >> 16, 1, most)), address(0)) { } catch { }
            }
        }
        vm.stopPrank();
        _check("after the campaign's lend");
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        uint256 reserveIn = _reserveIn(isToken0Out);
        _otherSwap(uint128(bound(seed >> 8, reserveIn / 100_000 + 1, reserveIn / 25 + 1)), isToken0Out);
        _check("after the campaign's swap");
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 2 days));
        pair.updateState();
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 spot = pair.spotWad();
        if (buy < spot || sell > spot) ++blocksWithTheSpotOutsideTheBand;
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_noLoanPostsLessThanTheSwapOfItsAmount() public view {
        assertEq(loansBelowTheirSwap, 0, "a loan posted less than a swap of its amount costs");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_borrowedNeverAboveBorrowableAfterALoanOrACloserMove() public view {
        assertEq(admissionsAboveTheBorrowable, 0, "a loan or a closer move left more borrowed than borrowable");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_noLoanOpensOrMovesInsideTheBuffer() public view {
        assertEq(loansInsideTheBuffer, 0, "a loan opened or moved closer inside the gap around the price");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_buyPriceAboveSpotAboveSellPriceAtEveryBlockOpening() public view {
        assertEq(blocksWithTheSpotOutsideTheBand, 0, "a block opened with the spot outside the buy and sell prices");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_thePoolIsNeverShort() public {
        _check("invariant");
    }

    function afterInvariant() public view {
        console2.log("LOANS-OPENED|loans, moves, settings changed", loansOpened, loansMoved, settingsChanged);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecBorrowInvariantDefaultCurve is HumanSpecBorrowInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecBorrowInvariantSpreadCurve is HumanSpecBorrowInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecBorrowInvariantExtremeCurve is HumanSpecBorrowInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 100, curve: 9, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }

    function _lastBorrowSettlesADueLiquidation_postsAtLeastTheNextSwap(uint256 seed) internal {
        bool isToken0 = seed % 2 == 0;
        uint256 opens = loansOpened;
        uint256 otherSideBorrowed = _borrowed(!isToken0);
        uint256 beforeTheBorrow = vm.snapshotState();
        handler.borrow(seed);
        assertEq(loansOpened, opens + 1, "the last borrow opens");
        LoanInfo memory loan = _loan(opened[opened.length - 1]);
        vm.revertToStateAndDelete(beforeTheBorrow);
        (uint128 unsettledIn,) = _p().quoteAmountIn(isToken0, loan.amount);
        (uint128 nextSwapIn,) = quoter.simulateAmountIn(address(pair), address(_collat(isToken0)), loan.amount);
        assertLt(loan.collateral, unsettledIn, "the collateral is below a swap quoted before the borrow's preamble");
        assertGe(loan.collateral, nextSwapIn, "the collateral covers the next swap of the amount, preamble included");
        handler.borrow(seed);
        assertLt(_borrowed(!isToken0), otherSideBorrowed, "the borrow's preamble liquidates the other side's due tick");
        invariant_noLoanPostsLessThanTheSwapOfItsAmount();
    }

    function test_borrow_fourBatchesASwapAndLongWaits_thePreambleLiquidatesFirst_theLoanCoversTheNextSwap() public {
        handler.borrowBatch(type(uint256).max);
        handler.wait(35_005_559_912_936_006_275);
        handler.borrowBatch(type(uint256).max);
        handler.wait(120_000_000_000_000_000_000_000);
        handler.borrowBatch(type(uint256).max);
        handler.swap(14_458);
        handler.borrowBatch(type(uint256).max);
        handler.wait(20_859_784_414_576_529_375_409_285_411_281_871_725_002_259_093_818_692_714_850_713_076_921);
        handler.wait(124_842_111_212_430_273_497);
        _lastBorrowSettlesADueLiquidation_postsAtLeastTheNextSwap(18_882_856_399_522_303_454_380_866_712_273_309_584);
    }

    function test_borrow_aLoanABatchAndAMonthOfWaits_thePreambleLiquidatesFirst_theLoanCoversTheNextSwap() public {
        uint256 fortyFourHours = 156_088_903_725_119_226_076_110_189_923_701_526_415_075_813_900_120_486;
        handler.borrow(1_574_360_917_627_578_839_231_533_997_627_851_731_611_432_705);
        handler.borrowBatch(
            57_815_022_151_131_386_756_303_782_211_187_007_940_748_075_867_886_491_464_141_064_982_387_492_939_866
        );
        for (uint256 i; i < 10; ++i) {
            handler.wait(fortyFourHours);
        }
        handler.wait(85);
        for (uint256 i; i < 7; ++i) {
            handler.wait(fortyFourHours);
        }
        _lastBorrowSettlesADueLiquidation_postsAtLeastTheNextSwap(5_062_364_094_458_098_092_938_575_849);
    }

    function test_borrow_twoBatchesFourteenSwapsAndAWait_thePreambleLiquidatesFirst_theLoanCoversTheNextSwap() public {
        handler.borrowBatch(4_008_245_000_328_494_197_865_248_445_582_050_781_688_084_871_340_866_199_877_102_154_734);
        handler.swap(22_732);
        handler.borrowBatch(3491);
        for (uint256 i; i < 13; ++i) {
            handler.swap(22_732);
        }
        handler.wait(37_723_772_273_266_022_403_663_262_333_874_183_270_936_664_295_101_274_609_673);
        _lastBorrowSettlesADueLiquidation_postsAtLeastTheNextSwap(
            8_556_239_318_943_943_218_388_683_544_911_614_600_217_837_398_488_702_091_845_494_605_288_897
        );
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecBorrowInvariantChangingSettings is HumanSpecBorrowInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 6 });
    }

    function _newHandler() internal override returns (HumanSpecBorrowInvariantHandler handler_) {
        handler_ = new HumanSpecBorrowSettingsInvariantHandler(this);
    }
}
