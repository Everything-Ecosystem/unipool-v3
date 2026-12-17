// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowParams,
    Delegation,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "../integration/UniPoolPairWallSwapMatrixFixture.t.sol";
import { deployUniPoolCapacityModelCurve } from "../utils/DeployArtifact.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

abstract contract HumanSpecRepayLiquidationFixture is UniPoolPairWallSwapMatrixFixture {
    uint256 internal constant ACTIONS = 28;

    struct Close {
        uint256 collateral;
        uint128 sellIn;
        uint256 flash;
        int256 delta0;
        int256 delta1;
        uint256 reserve0;
        uint256 reserve1;
        uint256 bobOutput;
        uint256 bobResting;
        int24 spotTick;
        uint256 fee0;
        uint256 fee1;
    }

    struct Snapshot {
        uint256 reserve0;
        uint256 reserve1;
        uint256 pair0;
        uint256 pair1;
        uint256 theBorrower0;
        uint256 theBorrower1;
        uint256 dave0;
        uint256 dave1;
        uint256 fee0;
        uint256 fee1;
        uint256 borrowed0;
        uint256 lpSupply;
        uint256 spot;
    }

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0B2);
    address internal carol = address(0xCA201);
    address internal dave = address(0xDA7E);
    address internal theBorrower;
    uint256 internal theBorrowerKey;

    LoanId[] internal theBorrowerLoans;
    LoanId internal carolLoan;
    LoanId internal skippedLoan;
    uint256 internal bobOrder;
    uint256[] internal bobOrders;
    int24 internal wallTick;
    string internal why;

    struct Knobs {
        uint8 when;
        bool ratios;
        uint16 borrowLimitBps;
        uint16 lendBorrowBps;
        uint32 lendFactorBps;
        bool penalty;
        uint16 penaltyBps;
        bool fees;
        uint24 lpFeePips;
        uint24 protocolFeePips;
        uint24 outFeePips;
        uint64 feeGamma;
        uint24 utilizationMaxPips;
        uint16 utilizationKinkBps;
        uint24 makerLentPips;
        uint24 makerPlainPips;
        bool rates;
        bool ratesOneSide;
        uint24 protocolInterestPips;
        uint16 optimalPointBps;
        uint32 rateBaseBps;
        uint32 rateOptimalBps;
        uint32 rateAddBps;
        bool band;
        uint64 priceDecay;
        uint16 toleranceBps;
        int16 tickBuffer;
        bool fill;
        uint16 fillMin;
        uint16 fillMax;
        bool lentBook;
        bool defaultPriceCaps;
        bool loanFee;
        uint24 loanFeePips;
    }

    Knobs internal knobs;
    bool internal lateApplied;
    bool internal guardMissed;
    uint256 internal lastAgeStep;
    uint256 internal stagedLend;
    uint256 internal openingPenalty;
    uint256 internal minimumSeed;
    int24[3] internal sellsPending;
    int24[3] internal sellsOther;
    bool[3] internal pendingPlaced;
    bool[3] internal otherPlaced;
    bool internal pendingSide = true;
    uint256 internal fillShareBps = 3000;

    struct PoolRead {
        uint256 reservePending;
        uint256 reserveOther;
        int256 surplusPending;
        int256 surplusOther;
        int256 coverPending;
        int256 coverOther;
        uint256 borrowedPending;
        int256 frontPending;
        uint256 feePending;
        uint256 feeOther;
        uint256 owedPending;
        uint256 owedOther;
        uint256 lpSupply;
        uint256 spot;
        uint256 worth;
        uint256 dueDebt;
    }

    struct Filled {
        bool ok;
        bytes4 err;
        uint256 out;
        uint256 used;
    }

    struct FillTally {
        uint256 ran;
        uint256 nothingToDeliver;
        uint256 refusedOtherwise;
        uint256 slot;
        uint256 skippedDebt;
        uint256 prepaid;
        uint256[6] brought;
        uint256[6] taken;
        uint256[6] gain;
        uint256[6] fromPrepaid;
    }

    FillTally internal lastFills;

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        MockERC20Flex(token).approve(msg.sender, amount + fee);
    }

    function _loopShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        s_ = Shape({
            tier: 10_000,
            curve: i % CURVES,
            fee: uint8(i % 4),
            decimals0: decimals[i % 5][0],
            decimals1: decimals[i % 5][1]
        });
    }

    function _census(function(Shape memory) internal returns (bool) scenario, string memory name, uint256 extra)
        internal
        returns (uint256 exercised_)
    {
        for (uint256 i; i < CURVES + extra; ++i) {
            Shape memory s = i < CURVES ? _loopShape(i) : _seededShape(uint256(keccak256(abi.encode(name, i))));
            why = "";
            uint256 snap = vm.snapshotState();
            bool ok = scenario(s);
            string memory reason = ok ? "" : string.concat("|", why);
            vm.revertToState(snap);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", name, "|", _shapeName(s), reason));
            if (ok) ++exercised_;
        }
        console2.log(string.concat("CENSUS|", name), exercised_, CURVES + extra);
    }

    function _resetActors() internal {
        delete theBorrowerLoans;
        delete bobOrders;
        if (theBorrower == address(0)) (theBorrower, theBorrowerKey) = makeAddrAndKey("borrower");
        _fund(theLender);
        _fund(bob);
        _fund(carol);
        _fund(dave);
        _fund(theBorrower);
        token0.mint(owner, 1e9 * _unit(true));
        token1.mint(owner, 1e9 * _unit(false));
    }

    function _fund(address who) internal {
        token0.mint(who, 1e12 * _unit(true));
        token1.mint(who, 1e12 * _unit(false));
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _openFresh(Shape memory s, uint256 units0, uint256 units1) internal {
        delete cellTicks;
        (token0, token1) = _orderedTokens(s.decimals0, s.decimals1);
        uint128 g0 = uint128(units0 * _unit(true));
        uint128 g1 = uint128(units1 * _unit(false));
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = _matrixCurve(s.curve);
        int256 minBuffer = int256(factory.minTickBuffer(s.tier, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), s.tier, g0, g1, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, _pairList());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairList());
        _resetActors();
        _early();
    }

    function _openSeasoned(Shape memory s) internal {
        _openShape(s);
        _nextBlock(5 days);
        pair.updateState();
        _resetActors();
        _early();
    }

    function _bothSides() internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](2);
        tokens_[0] = PairToken({ pair: _p(), isToken0: true });
        tokens_[1] = PairToken({ pair: _p(), isToken0: false });
    }

    function _early() internal {
        if (knobs.when == 1) _applyKnobs();
    }

    function _late() internal {
        if (knobs.when != 2 || lateApplied) return;
        lateApplied = true;
        _applyKnobs();
    }

    function _applyKnobs() internal {
        Knobs memory k = knobs;
        IUniPoolPair[] memory list = _pairList();
        if (k.penalty || k.fees) _applyFeeKnobs(k, list);
        if (k.ratios) {
            factory.setBorrowLimitBps(k.borrowLimitBps, list);
            factory.setLendBorrowBps(k.lendBorrowBps, list);
            factory.setLendFactor(k.lendFactorBps, _bothSides());
        }
        if (k.rates) {
            PairToken[] memory sides = _bothSides();
            if (k.ratesOneSide) {
                sides = new PairToken[](1);
                sides[0] = PairToken({ pair: _p(), isToken0: true });
            }
            factory.setInterestRates(
                InterestParams({
                    protocolInterestFeePips: k.protocolInterestPips,
                    optimalPointBps: k.optimalPointBps,
                    interestRateBaseBps: k.rateBaseBps,
                    interestRateOptimalBps: k.rateOptimalBps,
                    interestRateAddBps: k.rateAddBps
                }),
                sides
            );
        }
        if (k.fill) factory.setFillTicks(k.fillMin, k.fillMax, list);
        if (k.defaultPriceCaps) factory.setMaxBorrowPerTickAndRange(20_000, 5250, list);
        if (k.loanFee) factory.setProtocolLoanFeePips(k.loanFeePips, _bothSides());
        if (k.band) _applyBandKnobs(k, list);
    }

    function _applyFeeKnobs(Knobs memory k, IUniPoolPair[] memory list) internal {
        if (!k.fees) {
            (k.lpFeePips, k.protocolFeePips,) = _p().getFeesPips();
            (k.outFeePips, k.feeGamma) = _p().getDynamicFeeParams();
            (k.utilizationMaxPips, k.utilizationKinkBps) = _p().getUtilizationFee();
            (k.makerLentPips, k.makerPlainPips) = _p().getMakerFeesPips();
        }
        if (!k.penalty) k.penaltyBps = _p().getLiquidationPenaltyBps();
        (,, uint24 burn) = _p().getFeesPips();
        factory.setDynamicFee(0, 0, list);
        factory.setUtilizationFee(0, 10_000, list);
        factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, burn, 0, 0, 0, 0, list);
        factory.setLiquidationPenaltyBps(k.penaltyBps, list);
        factory.setFees(k.lpFeePips, k.protocolFeePips, burn, 0, 0, 0, 0, list);
        if (k.feeGamma != 0) factory.setDynamicFee(k.outFeePips, k.feeGamma, list);
        if (k.utilizationMaxPips != 0) factory.setUtilizationFee(k.utilizationMaxPips, k.utilizationKinkBps, list);
        factory.setMakerFees(k.makerLentPips, k.makerPlainPips, list);
    }

    function _applyBandKnobs(Knobs memory k, IUniPoolPair[] memory list) internal {
        factory.setSwapPriceToleranceBps(type(uint16).max, list);
        factory.setPriceDecay(k.priceDecay, list);
        factory.setTickBuffer(k.tickBuffer, list);
        if (k.toleranceBps == type(uint16).max) return;
        int16 buffer = k.tickBuffer;
        for (uint256 i; i < 200 && buffer < 20_000; ++i) {
            try factory.setSwapPriceToleranceBps(k.toleranceBps, list) {
                return;
            } catch {
                buffer += buffer / 8 + 1;
                factory.setTickBuffer(buffer, list);
            }
        }
        guardMissed = true;
    }

    function _knobsName() internal view returns (string memory name_) {
        Knobs memory k = knobs;
        name_ = k.when == 0 ? "base values" : k.when == 1 ? "set at the opening" : "changed after the opening";
        if (k.ratios) {
            name_ = string.concat(
                name_,
                "; reserve ratio, lend ratio, lend factor (bps) ",
                vm.toString(uint256(k.borrowLimitBps)),
                " ",
                vm.toString(uint256(k.lendBorrowBps)),
                " ",
                vm.toString(uint256(k.lendFactorBps))
            );
        }
        if (k.penalty) name_ = string.concat(name_, "; penalty (bps) ", vm.toString(uint256(k.penaltyBps)));
        if (k.fees) {
            name_ = string.concat(
                name_,
                "; fee LP, protocol, dynamic top, surcharge (pips) ",
                vm.toString(uint256(k.lpFeePips)),
                " ",
                vm.toString(uint256(k.protocolFeePips)),
                " ",
                vm.toString(uint256(k.feeGamma == 0 ? 0 : k.outFeePips)),
                " ",
                vm.toString(uint256(k.utilizationMaxPips))
            );
            name_ = string.concat(
                name_,
                "; maker share lent, plain (pips) ",
                vm.toString(uint256(k.makerLentPips)),
                " ",
                vm.toString(uint256(k.makerPlainPips))
            );
        }
        if (k.rates) {
            name_ = string.concat(
                name_,
                "; rate base, optimal, add (bps) ",
                vm.toString(uint256(k.rateBaseBps)),
                " ",
                vm.toString(uint256(k.rateOptimalBps)),
                " ",
                vm.toString(uint256(k.rateAddBps)),
                "; protocol share (pips) ",
                vm.toString(uint256(k.protocolInterestPips))
            );
        }
        if (k.band) {
            name_ = string.concat(
                name_,
                "; band seconds, guard (bps), tick buffer ",
                vm.toString(uint256(k.priceDecay)),
                " ",
                vm.toString(uint256(k.toleranceBps)),
                " ",
                vm.toString(int256(k.tickBuffer))
            );
        }
        if (k.fill) {
            name_ = string.concat(
                name_, "; fill ticks ", vm.toString(uint256(k.fillMin)), " ", vm.toString(uint256(k.fillMax))
            );
        }
        if (k.lentBook) name_ = string.concat(name_, "; Bob's order lent");
        if (k.defaultPriceCaps) name_ = string.concat(name_, "; per-price borrow caps at their default");
        if (k.loanFee) name_ = string.concat(name_, "; opening fee (pips) ", vm.toString(uint256(k.loanFeePips)));
    }

    function _baseRatios(bool withBorrowLimit, uint16 borrowLimitBps, uint32 lendFactorBps) internal {
        if (knobs.ratios && knobs.when == 1) return;
        if (withBorrowLimit) factory.setBorrowLimitBps(borrowLimitBps, _pairList());
        _setLendFactor(true, lendFactorBps);
    }

    function _agingRates(bool isToken0) internal {
        if (!knobs.rates) _maxRates(isToken0);
    }

    function _ageStep(bool isToken0) internal view returns (uint256 step_) {
        uint256 rate = isToken0 ? _p().calcVariableInterestRate0() : _p().calcVariableInterestRate1();
        if (rate == 0) return 0;
        step_ = FixedPointMathLib.min(FixedPointMathLib.max(uint256(12 hours) * 1e28 / rate, 1), 365 days);
    }

    function _lendUpTo(address who, bool isToken0, uint256 wanted) internal returns (uint256 booked_) {
        uint256 size = FixedPointMathLib.min(wanted, uint256(_p().getMaxLendAssets(isToken0)) * 99 / 100);
        if (size > 10 * _minAmount(isToken0)) booked_ = _lend(who, isToken0, size);
    }

    function _setLendFactor(bool isToken0, uint32 bps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setLendFactor(bps, tokens);
    }

    function _maxRates(bool isToken0) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _cap(bool isToken0) internal view returns (uint256 cap_) {
        cap_ = _p().getSideCap(isToken0);
    }

    function _borrowed(bool isToken0) internal view returns (uint256 borrowed_) {
        borrowed_ = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _lent(bool isToken0) internal view returns (uint256 lent_) {
        (,, uint128 supply, uint128 orders, uint128 collateral,) = _p().getSideLedger(isToken0);
        lent_ = uint256(supply) + orders + collateral;
    }

    function _reserve(bool isToken0) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0 ? r0 : r1;
    }

    function _minAmount(bool isToken0) internal view returns (uint256 min_) {
        (uint128 m0, uint128 m1) = _p().getMinTokenAmounts();
        min_ = isToken0 ? m0 : m1;
    }

    function _index(bool isToken0) internal view returns (uint256 index_) {
        index_ = _p().previewYieldAccumulator(isToken0);
    }

    function _supplyValue(address who, bool isToken0) internal view returns (uint256 value_) {
        (,, value_) = _p().getSupplyPosition(who, isToken0);
    }

    function _supplyShares(address who, bool isToken0) internal view returns (uint256 shares_) {
        (, shares_,) = _p().getSupplyPosition(who, isToken0);
    }

    function _value18(uint256 amount, bool isToken0) internal view returns (uint256 value_) {
        value_ = amount * 1e18 / _unit(isToken0);
    }

    function _availableBorrow(int24 tick, bool isToken0) internal view returns (uint256 room_) {
        try _p().getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _availableLentOrder(int24 tick, bool inputIsToken0) internal view returns (uint256 room_) {
        try _p().getAvailableLentOrder(tick, inputIsToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _borrowBase(bool isToken0) internal returns (int24 base_) {
        base_ = _lendTick(isToken0) + _p().getTickBuffer();
    }

    function _borrowAt(address who, bool isToken0, uint256 amount, int24 tick) internal returns (bool ok_, LoanId id_) {
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        vm.startPrank(who);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            (ok_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
        if (ok_ && who == theBorrower) theBorrowerLoans.push(id_);
    }

    function _borrowNear(address who, bool isToken0, uint256 amount, int24 from)
        internal
        returns (bool ok_, LoanId id_)
    {
        int24 base = _borrowBase(isToken0);
        for (int24 j = from; j < from + 40 && !ok_; ++j) {
            if (_availableBorrow(base + j, isToken0) >= amount) {
                (ok_, id_) = _borrowAt(who, isToken0, amount, base + j);
            }
        }
    }

    function _borrowLadder(bool isToken0, uint256 target) internal returns (uint256 borrowed_) {
        uint256 minAmount = _minAmount(isToken0);
        int24 base = _borrowBase(isToken0);
        uint256 start = _borrowed(isToken0);
        for (int24 j = 1; j < 80; ++j) {
            uint256 have = _borrowed(isToken0) - start;
            if (have >= target) break;
            uint256 amount = FixedPointMathLib.min(target - have, _availableBorrow(base + j, isToken0));
            if (amount <= 2 * minAmount) continue;
            (bool ok,) = _borrowAt(theBorrower, isToken0, amount, base + j);
            for (uint256 k; k < 8 && !ok && knobs.when != 0 && amount > 4 * minAmount; ++k) {
                amount /= 2;
                (ok,) = _borrowAt(theBorrower, isToken0, amount, base + j);
            }
        }
        borrowed_ = _borrowed(isToken0) - start;
    }

    function _repayTry(address payer, LoanId id, uint128 amount, address to, bool requireCash)
        internal
        returns (bool ok_, bool success_, uint256 remaining_, bytes4 err_)
    {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        RepayParams memory rp = RepayParams({
            loanId: id,
            amount: amount,
            to: to,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: requireCash,
            callbackData: ""
        });
        vm.startPrank(payer);
        try pair.repay(rp, batch) returns (bool success, uint256 remaining, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            (ok_, success_, remaining_) = (true, success, remaining);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _repayMeasured(LoanId id, uint128 amount) internal returns (uint256 paid_, uint256 got_) {
        LoanInfo memory loan = _p().getLoan(id);
        MockERC20Flex debt = loan.isToken0 ? token0 : token1;
        MockERC20Flex collateral = loan.isToken0 ? token1 : token0;
        uint256 debtBefore = debt.balanceOf(loan.owner);
        uint256 collateralBefore = collateral.balanceOf(loan.owner);
        (bool ok, bool success,,) = _repayTry(loan.owner, id, amount, address(0), false);
        assertTrue(ok, "the repay is not refused");
        assertTrue(success, "the repay finds the loan alive");
        paid_ = debtBefore - debt.balanceOf(loan.owner);
        got_ = collateral.balanceOf(loan.owner) - collateralBefore;
    }

    function _repayDelegation(
        LoanId id,
        uint128 amount,
        address to,
        bool requireCash,
        address executor,
        bytes memory cb
    ) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: id,
                    amount: amount,
                    to: to,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: requireCash,
                    callbackData: cb
                })
            )
        });
        delegation_ = Delegation({
            actions: actions,
            executor: executor,
            nonce: uint256(keccak256(abi.encode(id, amount, vm.getBlockTimestamp()))),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(theBorrowerKey, _p().hashDelegation(theBorrower, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _lend(address who, bool isToken0, uint256 assets) internal returns (uint256 booked_) {
        vm.startPrank(who);
        try pair.lendAssets(isToken0, uint128(assets), address(0)) returns (uint128, uint128 amount) {
            booked_ = amount;
        } catch { }
        vm.stopPrank();
    }

    function _unlendAssets(address who, bool isToken0, uint256 assets) internal returns (bool ok_, bytes4 err_) {
        vm.startPrank(who);
        try pair.unlendAssets(isToken0, uint128(assets), address(0)) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _orderTick(bool inputIsToken0, uint256 i) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = inputIsToken0 ? st - int24(int256(i)) : st + 1 + int24(int256(i));
    }

    function _placeAt(address who, bool inputIsToken0, uint256 amount, int24 tick, bool lent)
        internal
        returns (uint256 id_, uint256 escrowed_)
    {
        vm.startPrank(who);
        try pair.placeOrder(inputIsToken0, tick, uint128(amount), lent, address(0)) returns (
            uint256 id, uint128 escrowed, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            (id_, escrowed_) = (id, escrowed);
        } catch { }
        vm.stopPrank();
    }

    function _cancel(address who, uint256 id, bool requireCash)
        internal
        returns (bool ok_, uint256 paid_, bytes4 err_)
    {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.cancelOrder(id, 0, requireCash, address(0), batch) returns (uint256 paid, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            (ok_, paid_) = (true, paid);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _toggleCollateral(address who, LoanId id, bool lend) internal returns (bool ok_, bytes4 err_) {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        if (lend) {
            try pair.lendCollateral(id, batch) returns (bytes memory kept) {
                LoanBook.keep(LoanBook.BOOK, address(pair), kept);
                ok_ = true;
            } catch (bytes memory reason) {
                err_ = bytes4(reason);
            }
        } else {
            try pair.unlendCollateral(id, batch) returns (bytes memory kept) {
                LoanBook.keep(LoanBook.BOOK, address(pair), kept);
                ok_ = true;
            } catch (bytes memory reason) {
                err_ = bytes4(reason);
            }
        }
        vm.stopPrank();
    }

    function _swapAs(address who, bool isToken0Out, uint128 amountIn) internal {
        SwapParams memory sp =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: who, callBackData: "" });
        vm.prank(who);
        pair.swap(sp);
    }

    function _probe() internal returns (LiquidationResult memory r_) {
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        r_ = pair.liquidate(1000);
        vm.revertToState(snap);
    }

    function _liquidate() internal returns (LiquidationResult memory r_) {
        vm.prank(dave);
        r_ = pair.liquidate(1000);
    }

    function _active(LoanId id) internal view returns (bool active_) {
        active_ = _p().getIsLoanActive(id);
    }

    function _dueNow(LoanId id) internal returns (bool due_) {
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        pair.liquidate(1000);
        due_ = !_active(id);
        vm.revertToState(snap);
    }

    function _ageUntilDue(LoanId id) internal returns (bool due_) {
        bool side = _p().getLoan(id).isToken0;
        for (uint256 i; i < 70 && !due_; ++i) {
            uint256 step = _ageStep(side);
            if (step == 0) return false;
            lastAgeStep = step;
            _nextBlock(step);
            due_ = _dueNow(id);
        }
    }

    function _rewindToTheFirstDueSecond(LoanId id) internal {
        uint256 hi = vm.getBlockTimestamp();
        uint256 lo = hi - lastAgeStep;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            vm.warp(mid);
            if (_dueNow(id)) hi = mid;
            else lo = mid;
        }
        vm.warp(hi);
    }

    function _multiplierNow(bool isToken0) internal view returns (uint256 multiplier_) {
        multiplier_ = isToken0
            ? _p().previewInterestMultiplier0(vm.getBlockTimestamp())
            : _p().previewInterestMultiplier1(vm.getBlockTimestamp());
    }

    function _surplusE6(LoanInfo memory loan, uint256 debt, uint256 multiplier)
        internal
        view
        returns (int256 atMarket_, int256 atTick_)
    {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 tickPrice = _p().calcPriceAtTick(loan.tick, multiplier, 0, false);
        uint256 debt18 = _value18(debt, loan.isToken0);
        uint256 collateral18 = _value18(loan.collateral, !loan.isToken0);
        uint256 market18 = loan.isToken0 ? collateral18 * buy / 1e18 : collateral18 * 1e18 / sell;
        atMarket_ = (int256(market18) - int256(debt18)) * 1e6 / int256(debt18);
        atTick_ = (int256(collateral18 * 1e18 / tickPrice) - int256(debt18)) * 1e6 / int256(debt18);
    }

    function _take(Snapshot memory t) internal view {
        (t.reserve0, t.reserve1) = _p().getReserves();
        t.pair0 = token0.balanceOf(address(pair));
        t.pair1 = token1.balanceOf(address(pair));
        t.theBorrower0 = token0.balanceOf(theBorrower);
        t.theBorrower1 = token1.balanceOf(theBorrower);
        t.dave0 = token0.balanceOf(dave);
        t.dave1 = token1.balanceOf(dave);
        (t.fee0, t.fee1) = _p().getAccumulatedProtocolFees();
        t.borrowed0 = _p().getTotalBorrowed0();
        t.lpSupply = lpOf(address(pair)).totalSupply();
        t.spot = pair.spotWad();
    }

    function _gap(uint256 x, uint256 y) internal pure returns (uint256 gap_) {
        gap_ = x > y ? x - y : y - x;
    }

    function _nudgeToTickEdge() internal {
        int24 start = _spotTick();
        uint256 step = _reserveIn(true) / 8;
        for (uint256 level; level < 14; ++level) {
            for (uint256 i; i < 8; ++i) {
                uint256 snap = vm.snapshotState();
                if (!_otherSwap(uint128(step), true)) break;
                if (_spotTick() != start) {
                    vm.revertToState(snap);
                    break;
                }
            }
            step /= 2;
        }
    }

    function act(uint256 k) external {
        (uint256 r0, uint256 r1) = _p().getReserves();
        if (k == 0) {
            _swapAs(dave, true, uint128(r1 / 2000));
        } else if (k == 1) {
            _swapAs(dave, false, uint128(r0 / 2000));
        } else if (k == 2) {
            FillTickParams memory fp = FillTickParams({
                isToken0Out: true, tick: wallTick, amountIn: uint128(_unit(false)), amountOut: 0, to: dave
            });
            vm.prank(dave);
            pair.fillTick(fp);
        } else if (k == 3) {
            (uint256 b0, uint256 b1) = _p().previewMintBasis();
            vm.prank(theLender);
            pair.mint(uint128(b0 / 200), uint128(b1 / 200), theLender, "");
        } else if (k == 4) {
            uint256 amount = lpOf(address(pair)).balanceOf(lp) / 100;
            vm.prank(lp);
            pair.burn(amount, lp);
        } else if (k == 5 || k == 6) {
            bool side = k == 5;
            BorrowParams memory bp = BorrowParams({
                isToken0: side,
                loanParams: LoanParams({
                    amountOut: uint128((side ? r0 : r1) / 2000),
                    liquidationTick: _borrowBase(side) + _ticksFor(0.5e18),
                    maxCollateralIn: type(uint128).max
                }),
                owner: carol,
                to: carol,
                callbackData: ""
            });
            vm.prank(carol);
            pair.borrow(bp);
        } else if (k == 7) {
            _repayStrict(carol, carolLoan, _p().getLoan(carolLoan).amount / 2);
        } else if (k == 8 || k == 9) {
            bool side = k == 8;
            uint128 assets = uint128(10 * _unit(side));
            vm.prank(theLender);
            pair.lendAssets(side, assets, address(0));
        } else if (k == 10) {
            uint128 assets = uint128(_unit(true));
            vm.prank(theLender);
            pair.unlendAssets(true, assets, address(0));
        } else if (k == 11 || k == 12) {
            int24 tick = _orderTick(false, k == 11 ? 5 : 6);
            uint128 amount = uint128(10 * _unit(false));
            vm.prank(bob);
            pair.placeOrder(false, tick, amount, k == 12, address(0));
        } else if (k == 13) {
            bytes memory batch = OrderBook.batchOf(address(pair), bobOrder);
            vm.prank(bob);
            pair.cancelOrder(bobOrder, 0, false, address(0), batch);
        } else if (k == 14) {
            int24 tick = _spotTick() - _ticksFor(0.3e18);
            uint128 amount = uint128(10 * _unit(true));
            vm.prank(bob);
            pair.placeLiquidity(tick, amount, 0, 0, address(0));
        } else if (k == 15) {
            bytes memory batch = LoanBook.batchOf(address(pair), carolLoan);
            vm.prank(carol);
            pair.lendCollateral(carolLoan, batch);
        } else if (k == 16) {
            bytes memory batch = LoanBook.batchOf(address(pair), carolLoan);
            vm.prank(carol);
            pair.transferLoan(carolLoan, dave, batch);
        } else if (k == 17) {
            bytes memory batch = LoanBook.batchOf(address(pair), carolLoan);
            MoveLoanTickParams memory mp = MoveLoanTickParams({
                loanId: carolLoan,
                tick: _p().getLoan(carolLoan).tick + 2,
                maxCollateralIn: type(uint128).max,
                to: address(0),
                callbackData: ""
            });
            vm.prank(carol);
            pair.moveLoanTick(mp, batch);
        } else if (k == 18) {
            vm.prank(dave);
            pair.stabilize();
        } else if (k == 19) {
            vm.prank(dave);
            pair.distributeProtocolFees();
        } else if (k == 20) {
            vm.prank(dave);
            pair.liquidate();
        } else if (k == 21) {
            bytes[] memory inputs = new bytes[](1);
            inputs[0] = abi.encode(address(pair));
            vm.prank(dave);
            router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LIQUIDATE))), inputs);
        } else if (k == 22) {
            uint128 a0 = uint128(10 * _unit(true));
            uint128 a1 = uint128(10 * _unit(false));
            vm.prank(theLender);
            pair.repegDonate(a0, a1);
        } else if (k == 23) {
            pair.updateState();
        } else if (k == 24) {
            pair.flashLoan(address(token0), 100 * _unit(true), "");
        } else if (k == 25) {
            IERC20 lpToken = lpOf(address(pair));
            vm.prank(lp);
            lpToken.transfer(dave, 1000);
        } else if (k == 26) {
            (address supply0,) = _p().getSupplyTokens();
            vm.prank(theLender);
            IERC20(supply0).transfer(dave, 1000);
        } else {
            _repayStrict(theBorrower, skippedLoan, _p().getLoan(skippedLoan).amount);
        }
    }

    function _repayStrict(address payer, LoanId id, uint128 amount) internal {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        RepayParams memory rp = RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
        vm.prank(payer);
        (bool success,,) = pair.repay(rp, batch);
        require(success, "loan already liquidated");
    }

    function _exitOfTheTransferredShares() internal returns (bool ok_, bytes4 err_) {
        uint256 snap = vm.snapshotState();
        vm.prank(theLender);
        try _p().unlendShares(true, 1000, address(0)) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.revertToState(snap);
    }

    function _tryAct(uint256 k) internal returns (bool ok_, bytes4 err_) {
        try this.act(k) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
    }

    function _actName(uint256 k) internal pure returns (string memory name_) {
        string[28] memory names = [
            "swap taking token0 out",
            "swap bringing token0 in",
            "fillTick",
            "mint",
            "burn",
            "borrow token0",
            "borrow token1",
            "repay of another loan",
            "lend token0",
            "lend token1",
            "unlend token0",
            "place a plain order",
            "place a lent order",
            "cancel an order",
            "place liquidity",
            "lend a collateral",
            "transfer a loan",
            "move a loan further",
            "stabilize",
            "distribute protocol fees",
            "liquidate",
            "router liquidate",
            "repeg donation",
            "updateState",
            "flash loan",
            "LP token transfer",
            "supply token transfer",
            "repay of the skipped loan"
        ];
        name_ = names[k];
    }

    function _stage(Shape memory s, bool wantParked) internal returns (bool ok_) {
        if (!_stageBook(s, wantParked)) return false;
        _late();
        _agingRates(true);
        bool measured;
        for (uint256 i; i < 90 && !ok_; ++i) {
            uint256 step = _ageStep(true);
            if (step == 0) break;
            _nextBlock(step);
            LiquidationResult memory r = _probe();
            if (wantParked && r.parked0 && !measured) {
                measured = true;
                console2.log(
                    "NUM|one outside pass, then one action: ticks liquidated", r.liquidatedTicks0, _deadAfterAnAction()
                );
            }
            ok_ = wantParked ? _p().getMaxLendAssets(false) == 0 : (r.liquidatedTicks0 != 0 && !r.parked0 && !r.parked1);
        }
        if (!ok_) {
            why = wantParked ? "the liquidation was never skipped" : "the loan never came due";
            return false;
        }
        if (!wantParked) return true;
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        pair.stabilize();
        uint256 first = theBorrowerLoans.length;
        for (uint256 i; i < theBorrowerLoans.length && first == theBorrowerLoans.length; ++i) {
            if (_active(theBorrowerLoans[i])) first = i;
        }
        bool carolAlive = _active(carolLoan);
        vm.revertToState(snap);
        if (first == theBorrowerLoans.length || !carolAlive) {
            why = "no loan was left with its liquidation skipped";
            return false;
        }
        skippedLoan = theBorrowerLoans[first];
    }

    function _stageBook(Shape memory s, bool wantParked) internal returns (bool ok_) {
        _openFresh(s, 100_000, 50_000);
        _baseRatios(false, 0, wantParked ? 100_000 : 30_000);
        uint256 reserve0 = _reserve(true);
        uint256 lendSize = wantParked ? 3 * reserve0 : reserve0 / 10;
        if (knobs.ratios && knobs.when == 1) {
            lendSize = FixedPointMathLib.min(lendSize, uint256(_p().getMaxLendAssets(true)) * 99 / 100);
        }
        if (lendSize == 0 || _lend(theLender, true, lendSize) != lendSize) {
            why = "the lender's lend did not land";
            return false;
        }
        stagedLend = lendSize;
        (bobOrder,) = _placeAt(bob, false, 50 * _unit(false), _orderTick(false, 2), false);
        wallTick = _orderTick(true, 3);
        (uint256 wall,) = _placeAt(bob, true, 50 * _unit(true), wallTick, false);
        if (bobOrder == 0 || wall == 0) {
            why = "Bob's orders did not land";
            return false;
        }
        (ok_, carolLoan) = _borrowNear(carol, false, _reserve(false) / 400, 30);
        if (!ok_) {
            why = "Carol could not borrow";
            return false;
        }
        if (wantParked) {
            if (_borrowLadder(true, reserve0 * 13 / 10) <= reserve0) {
                why = "the borrower could not borrow more than the reserve";
                return false;
            }
        } else {
            (ok_,) = _borrowNear(theBorrower, true, reserve0 / 200, 1);
            if (!ok_) {
                why = "the borrower could not borrow";
                return false;
            }
        }
    }

    function _placeKind(bool inputIsToken0, uint256 kind, int24 tick) internal returns (bool placed_) {
        uint128 amount = uint128(50 * _unit(inputIsToken0));
        if (kind != 1) {
            (uint256 id,) = _placeAt(bob, inputIsToken0, amount, tick, kind == 2);
            return id != 0;
        }
        vm.startPrank(bob);
        try pair.placeLiquidity(tick, inputIsToken0 ? amount : 0, inputIsToken0 ? 0 : amount, 0, address(0)) returns (
            uint128 shares, uint128, uint128
        ) {
            placed_ = shares != 0;
        } catch { }
        vm.stopPrank();
    }

    function _stageSkipped(Shape memory s, bool side) internal returns (bool ok_) {
        _openFresh(s, 100_000, 50_000);
        if (!(knobs.ratios && knobs.when == 1)) _setLendFactor(side, 100_000);
        uint256 reserve = _reserve(side);
        uint256 lendSize = 3 * reserve;
        if (knobs.ratios && knobs.when == 1) {
            lendSize = FixedPointMathLib.min(lendSize, uint256(_p().getMaxLendAssets(side)) * 99 / 100);
        }
        if (lendSize == 0 || _lend(theLender, side, lendSize) != lendSize) {
            why = "the lender's lend did not land";
            return false;
        }
        for (uint256 kind; kind < 3; ++kind) {
            sellsPending[kind] = _orderTick(side, 2 + 2 * kind);
            sellsOther[kind] = _orderTick(!side, 2 + 2 * kind);
            pendingPlaced[kind] = _placeKind(side, kind, sellsPending[kind]);
            otherPlaced[kind] = _placeKind(!side, kind, sellsOther[kind]);
        }
        if (_borrowLadder(side, reserve * 13 / 10) <= reserve) {
            why = "the borrower could not borrow more than the reserve";
            return false;
        }
        _late();
        _agingRates(side);
        for (uint256 i; i < 90 && !ok_; ++i) {
            uint256 step = _ageStep(side);
            if (step == 0) break;
            _nextBlock(step);
            ok_ = _p().getMaxLendAssets(!side) == 0;
        }
        if (!ok_) why = "the liquidation was never skipped";
    }

    function _swapTry(address who, bool isToken0Out, uint256 amountIn) internal returns (bool ok_, bytes4 err_) {
        SwapParams memory sp = SwapParams({
            amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: who, callBackData: ""
        });
        vm.startPrank(who);
        try pair.swap(sp) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _swapOutOfThePendingSideIsFenced(bool side) internal returns (bool fenced_) {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _swapTry(dave, side, _reserve(!side) / 2000);
        vm.revertToState(snap);
        fenced_ = !ok && err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
    }

    function _settleAllButTheSkipped(bool side) internal returns (bool stillSkipped_) {
        for (uint256 i; i < 8; ++i) {
            (uint256 r0, uint256 r1) = _p().getReserves();
            vm.prank(dave);
            pair.stabilize();
            (uint256 a0, uint256 a1) = _p().getReserves();
            if (a0 == r0 && a1 == r1) break;
        }
        stillSkipped_ = _swapOutOfThePendingSideIsFenced(side);
    }

    function _deadAfterAnAction() internal returns (uint256 dead_) {
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        pair.stabilize();
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_active(theBorrowerLoans[i])) ++dead_;
        }
        vm.revertToState(snap);
    }
}

abstract contract HumanSpecRepayLiquidationScenarios is HumanSpecRepayLiquidationFixture {
    function _quiet() internal returns (bool quiet_) {
        LiquidationResult memory r = _probe();
        quiet_ = r.liquidatedTicks0 + r.liquidatedTicks1 == 0 && !r.parked0 && !r.parked1;
    }

    function _assertPartialsThenClose(LoanId id) internal {
        LoanInfo memory l0 = _p().getLoan(id);
        uint256 snap = vm.snapshotState();
        (uint256 paidFull, uint256 gotFull) = _repayMeasured(id, l0.amount);
        assertEq(gotFull, l0.collateral, "one full repay returns the whole collateral in tokens");
        assertFalse(_active(id), "the loan is closed");
        _check("full repay");
        vm.revertToState(snap);
        uint256 paid;
        uint256 got;
        LoanInfo memory before = l0;
        for (uint256 i; i < 3; ++i) {
            uint128 amount = i == 0 ? before.amount / 4 : i == 1 ? before.amount / 3 : before.amount;
            (uint256 p, uint256 g) = _repayMeasured(id, amount);
            paid += p;
            got += g;
            if (i == 2) break;
            LoanInfo memory left = _p().getLoan(id);
            uint256 released = before.collateral - left.collateral;
            uint256 principal = before.amount - left.amount;
            assertEq(g, released, "the tokens received are the collateral released");
            assertGt(principal, 0, "a partial repay writes principal off");
            assertLe(principal, amount, "never more principal than asked");
            assertLe(released * before.amount, uint256(before.collateral) * principal, "never more than the same share");
            assertGt(
                (released + 1) * before.amount,
                uint256(before.collateral) * (principal - 1),
                "the same share of the collateral, short by at most the worth of one unit of debt"
            );
            assertGe(p, principal, "the payer pays the principal and its interest");
            before = left;
        }
        assertEq(got, gotFull, "partial repays then the close return what one full repay returns");
        assertGe(paid, paidFull, "partial repays never cost less than one full repay");
        assertLe(paid - paidFull, 8, "partial repays cost the same as one full repay, to the rounding");
        assertFalse(_active(id), "the loan is closed after the last repay");
        _check("partial repays");
        console2.log("NUM|partial repay|collateral, paid in one go, paid in three", l0.collateral, paidFull, paid);
    }

    function _partialRepayScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        uint256 done;
        for (uint256 k; k < 2; ++k) {
            bool side = k == 0;
            (bool ok, LoanId id) = _borrowNear(theBorrower, side, _reserve(side) / 300, 3);
            if (!ok) continue;
            _late();
            _nextBlock(2 days);
            pair.updateState();
            if (!_quiet()) continue;
            _assertPartialsThenClose(id);
            ++done;
        }
        console2.log("SIDES|partial repay", done);
        exercised_ = done != 0;
        if (!exercised_) why = "no loan could be opened";
    }

    function _thirdPartyScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        (bool ok, LoanId id) = _borrowNear(theBorrower, true, _reserve(true) / 300, 3);
        if (!ok) {
            why = "the borrower could not borrow";
            return false;
        }
        _late();
        _nextBlock(1 days);
        pair.updateState();
        if (!_quiet()) {
            why = "a liquidation is pending";
            return false;
        }
        LoanInfo memory loan = _p().getLoan(id);
        uint256 snap = vm.snapshotState();
        (uint256 paidOwner, uint256 gotOwner) = _repayMeasured(id, loan.amount);
        vm.revertToState(snap);
        uint256[4] memory b = [
            token0.balanceOf(dave), token1.balanceOf(dave), token0.balanceOf(theBorrower), token1.balanceOf(theBorrower)
        ];
        Delegation memory d = _repayDelegation(id, loan.amount, address(0), false, address(0), "");
        bytes memory sig = _sign(d);
        bytes[] memory batches = LoanBook.batchesFor(address(pair), d);
        vm.prank(dave);
        pair.executeFor(theBorrower, d, sig, batches);
        assertEq(b[0] - token0.balanceOf(dave), paidOwner, "the third party pays exactly what the owner would pay");
        assertEq(token1.balanceOf(dave), b[1], "the third party receives no collateral");
        assertEq(token0.balanceOf(theBorrower), b[2], "the owner pays nothing");
        assertEq(token1.balanceOf(theBorrower) - b[3], gotOwner, "the collateral goes to the owner of the loan");
        assertEq(gotOwner, loan.collateral, "the whole collateral, in tokens");
        _check("delegated repay");
        exercised_ = true;
    }

    function _assertStrangerRefused(LoanId id, uint128 amount, address to, string memory what) internal {
        (bool ok,,, bytes4 err) = _repayTry(dave, id, amount, to, false);
        assertFalse(ok, string.concat(what, " by someone else is refused without the owner's signature"));
        assertEq(
            err, IUniPoolPairCore.UniPoolPairUnauthorized.selector, string.concat(what, ": refused as unauthorized")
        );
    }

    function _delegatedRepayTry(address caller, LoanId id, uint128 amount, address executor)
        internal
        returns (bool ok_, bytes4 err_)
    {
        Delegation memory d = _repayDelegation(id, amount, address(0), false, executor, "");
        bytes memory sig = _sign(d);
        bytes[] memory batches = LoanBook.batchesFor(address(pair), d);
        vm.startPrank(caller);
        try pair.executeFor(theBorrower, d, sig, batches) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _signatureOrNothingScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        (bool opened, LoanId id) = _borrowNear(theBorrower, true, _reserve(true) / 300, 3);
        if (!opened || !_quiet()) {
            why = "the borrower could not borrow, or a liquidation is pending";
            return false;
        }
        LoanInfo memory loan = _p().getLoan(id);
        _assertStrangerRefused(id, loan.amount, address(0), "a full repay");
        _assertStrangerRefused(id, loan.amount / 2, address(0), "a partial repay");
        _assertStrangerRefused(id, loan.amount, dave, "a repay that names the payer for the collateral");
        {
            (bool served, bytes4 err) = _delegatedRepayTry(dave, id, loan.amount, bob);
            assertFalse(served, "a signature the owner gave to someone else does not serve the third party");
            assertEq(err, IUniPoolPairCore.UniPoolPairUnauthorized.selector, "it is refused as unauthorized");
        }
        assertTrue(_active(id), "the loan is still open");
        assertEq(_p().getLoan(id).amount, loan.amount, "the debt is untouched");
        uint256 snap = vm.snapshotState();
        (uint256 paidOwner, uint256 gotOwner) = _repayMeasured(id, loan.amount);
        vm.revertToState(snap);
        uint256[3] memory b = [token0.balanceOf(dave), token1.balanceOf(dave), token1.balanceOf(theBorrower)];
        (bool ok,) = _delegatedRepayTry(dave, id, loan.amount, address(0));
        assertTrue(ok, "with the owner's signature the third party's repay passes");
        assertEq(b[0] - token0.balanceOf(dave), paidOwner, "the third party pays exactly what the owner would pay");
        assertEq(token1.balanceOf(dave), b[1], "the third party receives no collateral");
        assertEq(token1.balanceOf(theBorrower) - b[2], gotOwner, "the collateral goes to the owner of the loan");
        assertEq(gotOwner, loan.collateral, "the whole collateral, in tokens");
        assertFalse(_active(id), "the loan is closed");
        _check("signed repay by a third party");
        console2.log(
            "NUM|third party|debt, paid by the third party, collateral to the owner", loan.amount, paidOwner, gotOwner
        );
        exercised_ = true;
    }

    function _assertRefusedByTheRepayPause(address payer, LoanId id, uint128 amount) internal {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        RepayParams memory rp = RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, PairConstants.PAUSE_REPAY));
        vm.prank(payer);
        pair.repay(rp, batch);
    }

    function _otherActionsUnderTheRepayPause() internal returns (uint256 ran_) {
        bytes4 paused = IUniPoolPairCore.UniPoolPairPaused.selector;
        for (uint256 k; k < ACTIONS; ++k) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes4 err) = _tryAct(k);
            if (ok) _check(_actName(k));
            vm.revertToState(snap);
            console2.log(
                string.concat("ACT-REPAY-PAUSED|", _actName(k), ok ? "|ran" : err == paused ? "|paused" : "|other"),
                uint256(uint32(err))
            );
            if (k == 7 || k == 27) {
                assertFalse(ok, string.concat(_actName(k), ": refused while the repay is paused"));
                assertEq(err, paused, string.concat(_actName(k), ": refused by the pause"));
            } else {
                assertTrue(err != paused, string.concat(_actName(k), ": not cut by the pause of the repay"));
                if (k != 22) assertTrue(ok, string.concat(_actName(k), ": stays open while the repay is paused"));
                if (ok) ++ran_;
            }
        }
    }

    function _pausedRepayScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_stageBook(s, false)) return false;
        if (!_quiet()) {
            why = "a liquidation is pending";
            return false;
        }
        skippedLoan = theBorrowerLoans[0];
        LoanInfo memory loan = _p().getLoan(skippedLoan);
        factory.pause(PairConstants.PAUSE_REPAY, _pairList());
        assertEq(_p().getPausedMask(), PairConstants.PAUSE_REPAY, "the repay alone is paused");
        _assertRefusedByTheRepayPause(theBorrower, skippedLoan, loan.amount);
        _assertRefusedByTheRepayPause(theBorrower, skippedLoan, loan.amount / 2);
        _assertRefusedByTheRepayPause(carol, carolLoan, _p().getLoan(carolLoan).amount);
        {
            (bool signed, bytes4 err) = _delegatedRepayTry(dave, skippedLoan, loan.amount, address(0));
            assertFalse(signed, "the pause cuts the repay whoever pays");
            assertEq(err, IUniPoolPairCore.UniPoolPairPaused.selector, "the signed repay is refused by the pause too");
        }
        uint256 ran = _otherActionsUnderTheRepayPause();
        console2.log("NUM|paused repay|other actions that ran", ran);
        assertEq(ran, 25, "every other action of the list but the repeg donation runs while the repay is paused");
        factory.unpause(PairConstants.PAUSE_REPAY, _pairList());
        assertEq(_p().getPausedMask(), 0, "the pause is lifted");
        (, uint256 got) = _repayMeasured(skippedLoan, loan.amount);
        assertEq(got, loan.collateral, "once the pause is lifted the repay returns the whole collateral in tokens");
        assertFalse(_active(skippedLoan), "the loan is closed");
        _check("after the pause was lifted");
        exercised_ = ran != 0;
        if (!exercised_) why = "no other action ran";
    }

    function _assertFencedBySkipped(uint256 k) internal {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _tryAct(k);
        vm.revertToState(snap);
        assertFalse(ok, string.concat(_actName(k), ": refused while a liquidation is skipped"));
        assertEq(
            err,
            IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            string.concat(_actName(k), ": refused by the skipped liquidation")
        );
    }

    function _assertOpenWhileSkipped(uint256 k) internal {
        uint256 snap = vm.snapshotState();
        (bool ok,) = _tryAct(k);
        if (ok) _check(_actName(k));
        vm.revertToState(snap);
        assertTrue(ok, string.concat(_actName(k), ": stays open while a liquidation is skipped"));
    }

    function _assertSwapBackRefillsThePendingSide() internal {
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        pair.stabilize();
        _settleAllButTheSkipped(true);
        uint256 reserveBefore = _reserve(true);
        uint256 brought = reserveBefore / 2000;
        _swapAs(dave, false, uint128(brought));
        uint256 gain = _reserve(true) - reserveBefore;
        _check("after the swap that brings the pending token back");
        vm.revertToState(snap);
        assertGt(gain, 0, "the swap that brings the pending token back raises its reserve");
        assertLe(gain, brought, "the reserve gains at most what the swap brought");
        console2.log("NUM|money in while skipped|the swap back brought, the pending reserve gained", brought, gain);
    }

    function _assertRepayOfTheSkippedLoanPasses() internal {
        uint256 snap = vm.snapshotState();
        LoanInfo memory loan = _p().getLoan(skippedLoan);
        uint256 borrowedBefore = _borrowed(true);
        (uint256 paid, uint256 got) = _repayMeasured(skippedLoan, loan.amount);
        uint256 borrowedAfter = _borrowed(true);
        _check("after the repay of the skipped loan");
        vm.revertToState(snap);
        assertEq(got, loan.collateral, "the repay of the skipped loan returns its whole collateral in tokens");
        assertGe(paid, loan.amount, "the borrower brings the debt back, interest included");
        assertLe(borrowedAfter + loan.amount, borrowedBefore, "the borrowed total falls by the loan at least");
        console2.log("NUM|money in while skipped|the repay brought, collateral returned", paid, got);
    }

    function _moneyInWhileSkippedScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_stage(s, true)) return false;
        _check("skipped liquidation");
        uint8[5] memory bringMoney = [3, 8, 9, 12, 17];
        for (uint256 i; i < bringMoney.length; ++i) {
            _assertFencedBySkipped(bringMoney[i]);
        }
        uint8[7] memory sameWayAsTheLiquidation = [0, 4, 5, 6, 15, 16, 22];
        for (uint256 i; i < sameWayAsTheLiquidation.length; ++i) {
            _assertFencedBySkipped(sameWayAsTheLiquidation[i]);
        }
        uint8[8] memory open = [1, 7, 11, 13, 18, 20, 23, 27];
        for (uint256 i; i < open.length; ++i) {
            _assertOpenWhileSkipped(open[i]);
        }
        _assertSwapBackRefillsThePendingSide();
        _assertRepayOfTheSkippedLoanPasses();
        exercised_ = true;
    }

    function _pausedRepay(Shape memory s) internal returns (bool reached_, bool ok_, bytes4 err_, LoanId id_) {
        _openSeasoned(s);
        bool opened;
        (opened, id_) = _borrowNear(theBorrower, true, _reserve(true) / 300, 1);
        if (!opened || !_quiet()) return (false, false, err_, id_);
        factory.pause(PairConstants.PAUSE_REPAY, _pairList());
        (ok_,,, err_) = _repayTry(theBorrower, id_, _p().getLoan(id_).amount, address(0), false);
        reached_ = true;
    }

    function _neverBlockedScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        (bool okA, LoanId idA) = _borrowNear(theBorrower, true, _reserve(true) / 300, 3);
        (bool okB, LoanId idB) = _borrowNear(theBorrower, true, _reserve(true) / 300, 5);
        (bool okC, LoanId idC) = _borrowNear(theBorrower, false, _reserve(false) / 300, 3);
        if (!okA || !okB || !okC) {
            why = "the three loans could not be opened";
            return false;
        }
        _late();
        _nextBlock(1 days);
        pair.updateState();
        if (!_quiet()) {
            why = "a liquidation is pending";
            return false;
        }
        factory.pause(PairConstants.PAUSE_ENTRY | (PairConstants.PAUSE_EXIT & ~PairConstants.PAUSE_REPAY), _pairList());
        (, uint256 got) = _repayMeasured(idC, _p().getLoan(idC).amount);
        assertGt(got, 0, "a repay passes while every other door is paused");
        factory.unpause(PairConstants.PAUSE_ALL, _pairList());
        factory.setBorrowLimitBps(0, _pairList());
        factory.setLendBorrowBps(0, _pairList());
        if (_borrowed(true) <= _cap(true)) {
            why = "the debt could not be put over the limit";
            return false;
        }
        LoanInfo memory loanA = _p().getLoan(idA);
        (, got) = _repayMeasured(idA, loanA.amount / 2);
        assertEq(got, loanA.collateral - _p().getLoan(idA).collateral, "over the limit: a partial repay returns tokens");
        LoanInfo memory loanB = _p().getLoan(idB);
        (bool ok,,, bytes4 err) = _repayTry(theBorrower, idB, loanB.amount - 1, address(0), false);
        assertFalse(ok, "a partial repay may not leave less than the minimum loan");
        assertEq(err, IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector, "refused by the minimum loan size");
        (, got) = _repayMeasured(idB, loanB.amount);
        assertEq(got, loanB.collateral, "over the limit: a full repay returns the whole collateral in tokens");
        assertEq(
            _supplyShares(theBorrower, true) + _supplyShares(theBorrower, false),
            0,
            "no share is handed for a plain collateral"
        );
        _check("repay over the limit");
        exercised_ = true;
    }

    function _pauseThenLiquidationScenario(Shape memory s) internal returns (bool exercised_) {
        (bool reached, bool ok, bytes4 err, LoanId id) = _pausedRepay(s);
        if (!reached) {
            why = "the borrower could not borrow";
            return false;
        }
        assertFalse(ok, "main: a paused repay is refused");
        assertEq(err, IUniPoolPairCore.UniPoolPairPaused.selector, "main: refused by the pause");
        LoanInfo memory loan = _p().getLoan(id);
        _maxRates(true);
        if (!_ageUntilDue(id)) {
            why = "the loan never came due";
            return false;
        }
        uint256 collateralBefore = token1.balanceOf(theBorrower);
        _liquidate();
        assertFalse(_active(id), "main: the loan is liquidated while its repay is paused");
        factory.unpause(PairConstants.PAUSE_REPAY, _pairList());
        bool success;
        (ok, success,,) = _repayTry(theBorrower, id, loan.amount, address(0), false);
        assertTrue(ok, "main: the repay of a liquidated loan does not revert");
        assertFalse(success, "main: it reports the loan as liquidated");
        assertEq(token1.balanceOf(theBorrower), collateralBefore, "main: no collateral comes back");
        _check("pause then liquidation");
        exercised_ = true;
    }

    function _routerClose(LoanId id, Close memory c) internal {
        LoanInfo memory loan = _p().getLoan(id);
        Delegation memory d = _repayDelegation(
            id,
            loan.amount,
            address(router),
            false,
            address(router),
            abi.encode(IUniPoolModule.PaymentType.Transfer, address(router))
        );
        bytes[] memory sub = new bytes[](2);
        sub[0] = abi.encode(address(pair), d, _sign(d), LoanBook.batchesFor(address(pair), d));
        sub[1] = abi.encode(
            uint256(c.sellIn),
            uint128(c.flash),
            _closePath(),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        bytes[] memory outer = new bytes[](3);
        outer[0] = abi.encode(
            address(pair),
            address(token0),
            c.flash,
            abi.encodePacked(
                bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)), bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT))
            ),
            sub
        );
        outer[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        outer[2] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        bytes memory commands = abi.encodePacked(
            bytes1(uint8(Commands.UNIPOOL_FLASH)), bytes1(uint8(Commands.SWEEP)), bytes1(uint8(Commands.SWEEP))
        );
        vm.prank(theBorrower);
        router.execute(commands, outer);
    }

    function _closePath() internal view returns (address[] memory path_) {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) = (address(token1), address(pair), address(token0));
    }

    function _closeByHand(LoanId id, Close memory c) internal {
        _repayMeasured(id, _p().getLoan(id).amount);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            uint256(c.sellIn),
            uint128(c.flash),
            _closePath(),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.prank(theBorrower);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT))), inputs);
    }

    function _closeResult(Close memory c, uint256 before0, uint256 before1) internal view {
        c.delta0 = int256(token0.balanceOf(theBorrower)) - int256(before0);
        c.delta1 = int256(token1.balanceOf(theBorrower)) - int256(before1);
        (c.reserve0, c.reserve1) = _p().getReserves();
        OrderValue memory v = _p().getOrderValue(bobOrder);
        (c.bobOutput, c.bobResting) = (v.fixedOutput + v.yieldOutput, v.principal);
        c.spotTick = _spotTick();
        (c.fee0, c.fee1) = _p().getAccumulatedProtocolFees();
    }

    function _assertSaleIsAPlainSwap(LoanId id, Close memory h, uint256 before0, uint256 before1) internal {
        Close memory d;
        d.sellIn = h.sellIn;
        _repayMeasured(id, _p().getLoan(id).amount);
        _swapAs(theBorrower, true, d.sellIn);
        _closeResult(d, before0, before1);
        assertEq(d.delta0, h.delta0, "the sale pays what a plain swap on the pair pays");
        assertEq(d.delta1, h.delta1, "the sale takes what a plain swap on the pair takes");
        assertEq(d.reserve0, h.reserve0, "a plain swap leaves the same reserve of the debt token");
        assertEq(d.reserve1, h.reserve1, "a plain swap leaves the same reserve of the collateral token");
        assertEq(d.fee0, h.fee0, "the sale leaves the protocol the fee of a plain swap (debt token)");
        assertEq(d.fee1, h.fee1, "the sale leaves the protocol the fee of a plain swap (collateral token)");
        assertEq(d.bobOutput, h.bobOutput, "a plain swap fills Bob's order the same");
        assertEq(d.bobResting, h.bobResting, "a plain swap leaves Bob's order resting the same");
    }

    function _routerCloseScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 250_000, 100);
        _nudgeToTickEdge();
        uint256 debt = 2000 * _unit(true);
        int24 base = _borrowBase(true);
        int24 chosen;
        bool found;
        bool any;
        for (int24 j = 1; j <= 141 && !found; j += 5) {
            uint256 snap = vm.snapshotState();
            (bool ok, LoanId probe) = _borrowAt(theBorrower, true, debt, base + j);
            uint256 collateral = ok ? _p().getLoan(probe).collateral : 0;
            vm.revertToState(snap);
            if (collateral >= 2 * _unit(false)) found = true;
            if (ok) (chosen, any) = (base + j, true);
        }
        found = found || any;
        if (!found) {
            why = "the 2000 loan could not be opened";
            return false;
        }
        delete theBorrowerLoans;
        (, LoanId id) = _borrowAt(theBorrower, true, debt, chosen);
        int24 bobTick = _orderTick(true, 0);
        (bobOrder,) = _placeAt(bob, true, 500 * _unit(true), bobTick, knobs.lentBook);
        if (bobOrder == 0) {
            why = "Bob's order did not land";
            return false;
        }
        _late();
        if (guardMissed) {
            why = "the price guard could not be armed";
            return false;
        }
        Close memory a;
        a.collateral = _p().getLoan(id).collateral;
        a.flash = debt + debt / 1000;
        {
            uint256 snap = vm.snapshotState();
            _repayMeasured(id, uint128(debt));
            try _p().quoteAmountIn(true, uint128(a.flash)) returns (uint128 needIn, uint128) {
                a.sellIn = needIn;
            } catch { }
            vm.revertToState(snap);
        }
        if (a.sellIn == 0 || a.sellIn >= a.collateral) {
            why = "the sale of the collateral could not be sized";
            return false;
        }
        Close memory h;
        (h.collateral, h.flash, h.sellIn) = (a.collateral, a.flash, a.sellIn);
        uint256 before0 = token0.balanceOf(theBorrower);
        uint256 before1 = token1.balanceOf(theBorrower);
        uint256 start = vm.snapshotState();
        _closeByHand(id, h);
        _closeResult(h, before0, before1);
        _check("close by hand");
        vm.revertToState(start);
        _assertSaleIsAPlainSwap(id, h, before0, before1);
        vm.revertToState(start);
        _routerClose(id, a);
        _closeResult(a, before0, before1);
        assertEq(a.fee0, h.fee0, "same protocol fee on the debt token");
        assertEq(a.fee1, h.fee1, "same protocol fee on the collateral token");
        assertFalse(_active(id), "the position is closed in one transaction");
        assertEq(token0.balanceOf(address(router)) + token1.balanceOf(address(router)), 0, "the router keeps nothing");
        assertEq(a.delta1, int256(a.collateral) - int256(uint256(a.sellIn)), "what was not sold comes back");
        assertEq(a.delta1, h.delta1, "same collateral left as a repay then a swap done by hand");
        assertEq(a.delta0, h.delta0, "same debt-token result as a repay then a swap done by hand");
        assertEq(a.reserve0, h.reserve0, "same pool reserve of the debt token");
        assertEq(a.reserve1, h.reserve1, "same pool reserve of the collateral token");
        assertEq(a.bobOutput, h.bobOutput, "Bob's order is filled the same");
        assertEq(a.bobResting, h.bobResting, "Bob's order rests the same");
        if (a.spotTick < bobTick) {
            if (!knobs.lentBook) assertEq(a.bobResting, 0, "Bob's order was on the way: it is filled whole");
            assertGt(a.bobOutput, 0, "Bob is owed the collateral token he bought");
        }
        _check("close by the router");
        console2.log("NUM|close|collateral, sold, left", a.collateral, a.sellIn, uint256(a.delta1));
        console2.log("NUM|close|Bob bought, Bob resting, crossed", a.bobOutput, a.bobResting, a.spotTick < bobTick);
        exercised_ = a.spotTick < bobTick;
        if (!exercised_) why = "closed, but the sale did not reach Bob's tick";
    }

    function _dueActionsScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_stage(s, false)) return false;
        LoanId due = theBorrowerLoans[0];
        uint256 proven;
        for (uint256 k; k < ACTIONS - 1; ++k) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes4 err) = _tryAct(k);
            bool liquidated = !_active(due);
            if (ok) _check(_actName(k));
            vm.revertToState(snap);
            console2.log(
                string.concat("ACT-DUE|", _actName(k), ok ? "|ran" : "|refused", liquidated ? "|liquidated" : "|not"),
                uint256(uint32(err))
            );
            if (!ok) continue;
            if (k <= 22 || k == 26) {
                assertTrue(liquidated, string.concat(_actName(k), ": the due loan is liquidated first"));
                ++proven;
            } else {
                assertFalse(liquidated, string.concat(_actName(k), ": runs no liquidation"));
            }
        }
        console2.log("NUM|actions that liquidated the due loan first", proven);
        exercised_ = proven >= 12;
        if (!exercised_) why = "too few actions ran";
    }

    function _parkedExpected(uint256 k) internal pure returns (bool fenced_) {
        fenced_ = k == 0 || k == 3 || k == 4 || k == 5 || k == 6 || k == 8 || k == 9 || k == 12 || k == 15 || k == 16
            || k == 17 || k == 22;
    }

    function _parkedMustRun(uint256 k) internal pure returns (bool open_) {
        open_ = k == 1 || k == 7 || k == 11 || k == 13 || k == 18 || k == 20 || k == 23 || k == 27;
    }

    function _parkedActionsScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_stage(s, true)) return false;
        _check("skipped liquidation");
        bytes4 parked = IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        for (uint256 k; k < ACTIONS; ++k) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes4 err) = _tryAct(k);
            if (ok) _check(_actName(k));
            vm.revertToState(snap);
            console2.log(
                string.concat("ACT-SKIPPED|", _actName(k), ok ? "|ran" : err == parked ? "|blocked" : "|other"),
                uint256(uint32(err))
            );
            if (k == 26) {
                assertFalse(ok, string.concat(_actName(k), ": refused while a liquidation is skipped"));
                (bool exits, bytes4 exitErr) = _exitOfTheTransferredShares();
                assertEq(
                    err,
                    exits ? parked : exitErr,
                    string.concat(_actName(k), ": refused as its exit is, else by the skipped liquidation")
                );
            } else if (_parkedExpected(k)) {
                assertFalse(ok, string.concat(_actName(k), ": refused while a liquidation is skipped"));
                assertEq(err, parked, string.concat(_actName(k), ": refused by the skipped liquidation"));
            } else {
                assertTrue(err != parked, string.concat(_actName(k), ": not fenced by the skipped liquidation"));
                if (_parkedMustRun(k)) assertTrue(ok, string.concat(_actName(k), ": stays open"));
            }
        }
        exercised_ = true;
    }

    function _lendersBlockedThenWholeScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_stage(s, true)) return false;
        uint256 lentPrincipal = stagedLend;
        uint256 valueBefore = _supplyValue(theLender, true);
        uint256 indexBefore = _index(true);
        LiquidationResult memory r = _liquidate();
        assertTrue(r.parked0, "the liquidation the reserve cannot absorb is skipped");
        assertGe(_index(true), indexBefore, "the lenders' index never goes down");
        assertGe(_supplyValue(theLender, true), valueBefore, "the lender's lend is worth no less");
        (bool out,) = _unlendAssets(theLender, true, _supplyValue(theLender, true));
        assertFalse(out, "the lender cannot leave whole while the liquidation is skipped");
        uint256 stillOpen;
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_active(theBorrowerLoans[i])) continue;
            LoanInfo memory loan = _p().getLoan(theBorrowerLoans[i]);
            uint256 before = token1.balanceOf(theBorrower);
            (bool ok, bool success,,) = _repayTry(theBorrower, theBorrowerLoans[i], loan.amount, address(0), false);
            assertTrue(ok, "a repay is never refused while a liquidation is skipped");
            if (!success) continue;
            assertEq(
                token1.balanceOf(theBorrower) - before, loan.collateral, "the plain collateral comes back in tokens"
            );
            ++stillOpen;
        }
        assertGt(stillOpen, 0, "the borrower repaid at least one loan whose liquidation was skipped");
        r = _liquidate();
        assertFalse(r.parked0 || r.parked1, "once the money is back nothing is skipped any more");
        uint256 value = _supplyValue(theLender, true);
        uint256 before0 = token0.balanceOf(theLender);
        (out,) = _unlendAssets(theLender, true, value);
        assertTrue(out, "once the money is back the lender leaves");
        assertEq(token0.balanceOf(theLender) - before0, value, "paid in tokens");
        assertGe(value, lentPrincipal, "the lender leaves with at least what he lent");
        _check("after the money came back");
        console2.log("NUM|skipped then healed|lent, left with, loans repaid", lentPrincipal, value, stillOpen);
        exercised_ = true;
    }

    function _bobBook() internal returns (bool placed_) {
        for (uint256 i; i < 3; ++i) {
            (uint256 placed,) = _placeAt(bob, true, 100 * _unit(true), _orderTick(true, i), false);
            if (placed != 0) bobOrders.push(placed);
        }
        if (knobs.lentBook) {
            (uint256 lent,) = _placeAt(bob, true, 100 * _unit(true), _orderTick(true, 1), true);
            if (lent != 0) bobOrders.push(lent);
        }
        wallTick = _orderTick(true, 2);
        vm.startPrank(bob);
        try pair.placeLiquidity(wallTick, uint128(100 * _unit(true)), 0, 0, address(0)) { } catch { }
        vm.stopPrank();
        placed_ = bobOrders.length != 0;
    }

    function _bookHash() internal view returns (bytes32 hash_) {
        hash_ = keccak256(abi.encode(_p().getLiquidityPosition(bob, wallTick), _p().getFlipCell(wallTick)));
        for (uint256 i; i < bobOrders.length; ++i) {
            OrderValue memory v = _p().getOrderValue(bobOrders[i]);
            hash_ = keccak256(abi.encode(hash_, v.closed, v.principal, v.shares, v.fixedOutput, v.yieldOutput));
        }
    }

    function _assertSeizure(LoanInfo memory loan, LiquidationResult memory r, Snapshot memory b, Snapshot memory a)
        internal
        pure
    {
        assertEq(r.liquidatedTicks0, 1, "one tick is liquidated");
        assertEq(r.totalPositions0, 1, "one loan is liquidated");
        assertEq(r.totalAmount0, loan.amount, "the whole debt principal is erased");
        assertEq(r.totalCollateral1, loan.collateral, "the whole collateral is seized");
        assertEq(a.reserve1 - b.reserve1, loan.collateral, "the whole collateral joins the LP reserve");
        assertGe(b.reserve0 - a.reserve0, loan.amount, "the LP reserve gives the principal up");
        assertEq(b.borrowed0 - a.borrowed0, loan.amount, "the borrowed total drops by the principal");
        assertEq(a.pair0, b.pair0, "no debt token moves");
        assertEq(a.pair1, b.pair1, "no collateral token moves");
        assertEq(a.theBorrower0, b.theBorrower0, "the borrower receives no debt token");
        assertEq(a.theBorrower1, b.theBorrower1, "the borrower receives no collateral");
        assertEq(a.dave0, b.dave0, "the caller is paid nothing in the debt token");
        assertEq(a.dave1, b.dave1, "the caller is paid nothing in the collateral token");
        assertEq(a.fee1, b.fee1, "the protocol takes nothing of the seized collateral");
        assertLe(a.fee0, b.fee0, "the protocol takes no fee on the erased debt");
        assertEq(a.lpSupply, b.lpSupply, "the LP supply does not move");
    }

    function _assertNothingLeftToRepay(LoanId id, LoanInfo memory loan, Snapshot memory a) internal {
        assertFalse(_active(id), "the loan is dead");
        (bool okR, bool success, uint256 remaining,) = _repayTry(theBorrower, id, loan.amount, address(0), false);
        assertTrue(okR, "the repay of a liquidated loan does not revert");
        assertFalse(success, "it reports the loan as liquidated");
        assertEq(remaining, 0, "nothing is left to repay");
        assertEq(token0.balanceOf(theBorrower), a.theBorrower0, "it pulls no debt token");
        assertEq(token1.balanceOf(theBorrower), a.theBorrower1, "it returns no collateral");
    }

    function _liquidationOutcomeScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 100_000, 50_000);
        _nudgeToTickEdge();
        (bool ok, LoanId id) = _borrowNear(theBorrower, true, _reserve(true) / 40, 1);
        if (!ok) {
            why = "the borrower could not borrow";
            return false;
        }
        int24 firstTick = _orderTick(true, 0);
        if (!_bobBook()) {
            why = "Bob's orders did not land";
            return false;
        }
        _late();
        if (guardMissed) {
            why = "the price guard could not be armed";
            return false;
        }
        _agingRates(true);
        if (!_ageUntilDue(id)) {
            why = "the loan never came due";
            return false;
        }
        _rewindToTheFirstDueSecond(id);
        LoanInfo memory loan = _p().getLoan(id);
        bytes32 book = _bookHash();
        uint256 multiplier = _multiplierNow(true);
        Snapshot memory b;
        _take(b);
        vm.recordLogs();
        LiquidationResult memory r = _liquidate();
        (, uint256 fills) = _logs(vm.getRecordedLogs());
        Snapshot memory a;
        _take(a);
        assertEq(fills, 0, "a liquidation fills no order");
        assertEq(_bookHash(), book, "Bob's orders and his liquidity position are untouched");
        _assertSeizure(loan, r, b, a);
        _assertNothingLeftToRepay(id, loan, a);
        (int256 atMarket, int256 atTick) = _surplusE6(loan, r.debtBefore0, multiplier);
        assertGe(atTick, 0, "at the tick's price the seized collateral covers the debt");
        assertGe(
            atMarket, -1, "liquidated at its first due second, the seized collateral covers the debt at the market"
        );
        console2.log(
            string.concat(
                "NUM|liquidation|surplus over the debt, millionths: at the market, at the tick's price|",
                vm.toString(atMarket),
                "|",
                vm.toString(atTick)
            )
        );
        console2.log("NUM|liquidation|reserve given up beyond the principal", b.reserve0 - a.reserve0 - loan.amount);
        _check("liquidation");
        console2.log("CROSSED|liquidation moved the price past Bob's first order", _spotTick() < firstTick);
        exercised_ = true;
    }

    function _penaltySide(bool side) internal returns (bool exercised_) {
        (bool ok, LoanId id) = _borrowNear(theBorrower, side, _reserve(side) / 60, 1);
        if (!ok) return false;
        uint256 penaltyAtOpening = _p().getLiquidationPenaltyBps();
        _late();
        if (guardMissed) return false;
        _agingRates(side);
        if (!_ageUntilDue(id)) return false;
        LoanInfo memory loan = _p().getLoan(id);
        {
            uint256 snap = vm.snapshotState();
            uint256 lateMultiplier = _multiplierNow(side);
            LiquidationResult memory late = _liquidate();
            (int256 lateMarket,) = _surplusE6(loan, side ? late.debtBefore0 : late.debtBefore1, lateMultiplier);
            vm.revertToState(snap);
            console2.log(
                string.concat(
                    "NUM|penalty|liquidated one aging step late: surplus at the market, millionths|",
                    vm.toString(lateMarket)
                ),
                lastAgeStep
            );
        }
        _rewindToTheFirstDueSecond(id);
        uint256 multiplier = _multiplierNow(side);
        Snapshot memory b;
        _take(b);
        LiquidationResult memory r = _liquidate();
        Snapshot memory a;
        _take(a);
        assertFalse(_active(id), "the loan is liquidated at its first due second");
        (int256 atMarket, int256 atTick) = _surplusE6(loan, side ? r.debtBefore0 : r.debtBefore1, multiplier);
        int256 penalty = int256(penaltyAtOpening) * 100;
        assertApproxEqAbs(atTick, penalty, 20, "at the tick's price the collateral is worth the debt plus the penalty");
        assertLe(atMarket, penalty + 20, "at the market the surplus is never more than the penalty");
        assertGe(
            atMarket, penalty - 100, "liquidated at its first due second, the surplus at the market is the penalty"
        );
        if (side) {
            assertEq(a.reserve1 - b.reserve1, loan.collateral, "the whole collateral, surplus included, joins the LPs");
            assertEq(a.fee1, b.fee1, "the protocol takes nothing of the surplus");
        } else {
            assertEq(a.reserve0 - b.reserve0, loan.collateral, "the whole collateral, surplus included, joins the LPs");
            assertEq(a.fee0, b.fee0, "the protocol takes nothing of the surplus");
        }
        assertEq(a.dave0, b.dave0, "the caller takes nothing of the surplus (token0)");
        assertEq(a.dave1, b.dave1, "the caller takes nothing of the surplus (token1)");
        assertEq(a.theBorrower0, b.theBorrower0, "the borrower gets nothing back (token0)");
        assertEq(a.theBorrower1, b.theBorrower1, "the borrower gets nothing back (token1)");
        assertEq(a.lpSupply, b.lpSupply, "no LP share is minted or burned");
        _check("penalty");
        console2.log(
            string.concat(
                side ? "NUM|penalty|long: " : "NUM|penalty|short: ",
                "penalty at the opening, penalty now (bps); surplus at the market, at the tick (millionths)|",
                vm.toString(penaltyAtOpening),
                "|",
                vm.toString(uint256(_p().getLiquidationPenaltyBps())),
                "|",
                vm.toString(atMarket),
                "|",
                vm.toString(atTick)
            )
        );
        exercised_ = true;
    }

    function _penaltyScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 100_000, 50_000);
        uint256 snap = vm.snapshotState();
        bool long = _penaltySide(true);
        vm.revertToState(snap);
        bool short = _penaltySide(false);
        console2.log("SIDES|penalty: long, short", long, short);
        exercised_ = long || short;
        if (!exercised_) why = "no loan could be opened and aged to its liquidation";
    }

    function _reachableNow(LoanId id) internal returns (bool reachable_) {
        uint256 snap = vm.snapshotState();
        _nextBlock(_p().getPriceDecay() + 1);
        _liquidate();
        reachable_ = !_active(id);
        vm.revertToState(snap);
    }

    function _pushPast(bool side, LoanId id) internal returns (bool reachable_) {
        uint256 top = _reserveIn(side) / 15;
        uint256 chunk = top;
        uint256 swaps;
        uint256 blocks;
        uint256 mostSwaps = _p().getSwapPriceToleranceBps() == type(uint16).max ? 40 : 400;
        for (uint256 i; i < 2000 && !reachable_ && swaps < mostSwaps && blocks < 200; ++i) {
            if (_otherSwap(uint128(chunk), side)) {
                ++swaps;
                reachable_ = _reachableNow(id);
            } else if (chunk > top / 512) {
                chunk /= 2;
            } else {
                _nextBlock(_p().getPriceDecay() + 1);
                chunk = FixedPointMathLib.min(chunk * 8, top);
                ++blocks;
            }
        }
    }

    function _laggingAgainstTheLoan(LoanInfo memory loan, uint256 multiplier)
        internal
        view
        returns (uint256 lagging_, uint256 loanPrice_)
    {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 tickPrice = _p().calcPriceAtTick(loan.tick, multiplier, 0, false);
        (lagging_, loanPrice_) = loan.isToken0 ? (buy, 1e36 / tickPrice) : (sell, tickPrice);
    }

    function _assertLiquidatedOnTheLaggingPrice(LoanId id, LoanInfo memory loan, string memory when) internal {
        uint256 multiplier = _multiplierNow(loan.isToken0);
        _liquidate();
        (uint256 lagging, uint256 loanPrice) = _laggingAgainstTheLoan(loan, multiplier);
        uint256 spot = pair.spotWad();
        if (_gap(lagging, loanPrice) * 1e6 < loanPrice) return;
        bool reached = loan.isToken0 ? lagging < loanPrice : lagging > loanPrice;
        assertEq(!_active(id), reached, string.concat(when, ": liquidated exactly when the lagging price is there"));
        console2.log(
            string.concat(
                loan.isToken0 ? "NUM|band|long, " : "NUM|band|short, ", when, ": lagging price, loan price, spot"
            ),
            lagging,
            loanPrice,
            spot
        );
        console2.log(string.concat("NUM|band|", when, ": liquidated"), !_active(id));
    }

    function _bandSide(bool side) internal returns (bool exercised_) {
        (bool ok, LoanId id) = _borrowNear(theBorrower, side, _reserve(side) / 400, 1);
        if (!ok) return false;
        _late();
        if (guardMissed) return false;
        LoanInfo memory loan = _p().getLoan(id);
        if (!_pushPast(side, id)) return false;
        uint256 decay = _p().getPriceDecay();
        _liquidate();
        assertTrue(_active(id), "same block: the spot is past the loan's price and the loan lives");
        {
            (uint256 lagging, uint256 loanPrice) = _laggingAgainstTheLoan(loan, _multiplierNow(side));
            uint256 spot = pair.spotWad();
            if (_gap(spot, loanPrice) * 1e6 > loanPrice) {
                assertTrue(side ? spot < loanPrice : spot > loanPrice, "the spot is past the loan's price");
            }
            assertTrue(side ? lagging > loanPrice : lagging < loanPrice, "the lagging price is not there yet");
            console2.log(
                side
                    ? "NUM|band|long, same block: buy, loan price, spot"
                    : "NUM|band|short, same block: sell, loan price, spot",
                lagging,
                loanPrice,
                spot
            );
        }
        if (decay >= 4) {
            _nextBlock(decay / 4);
            _assertLiquidatedOnTheLaggingPrice(id, loan, "a quarter of the band's delay later");
        }
        if (_active(id) && decay >= 2) {
            _nextBlock(decay / 2);
            _assertLiquidatedOnTheLaggingPrice(id, loan, "three quarters of the band's delay later");
        }
        _nextBlock(decay);
        _liquidate();
        assertFalse(_active(id), "once the lagging price reaches the loan's price the loan is liquidated");
        _check("band trigger");
        exercised_ = true;
    }

    function _bandTriggerScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 100_000, 50_000);
        if (guardMissed) {
            why = "the price guard could not be armed";
            return false;
        }
        uint256 snap = vm.snapshotState();
        bool long = _bandSide(true);
        vm.revertToState(snap);
        bool short = _bandSide(false);
        console2.log("SIDES|band trigger: long, short", long, short);
        exercised_ = long && short;
        if (!exercised_) why = long ? "the short side was not reached" : "the long side was not reached";
    }

    function _assertAllDead(LoanId[] memory carols, uint256 n1, string memory what) internal view {
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            assertFalse(
                _active(theBorrowerLoans[i]), string.concat(what, ": every due loan of the borrower is liquidated")
            );
        }
        for (uint256 i; i < n1; ++i) {
            assertFalse(_active(carols[i]), string.concat(what, ": every due loan of Carol is liquidated"));
        }
    }

    function _allDueScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 100_000, 50_000);
        LoanId[] memory carols = new LoanId[](3);
        uint256 n1;
        {
            int24 base0 = _borrowBase(true);
            for (int24 j = 1; j <= 5; ++j) {
                _borrowAt(theBorrower, true, _reserve(true) / 500, base0 + j);
            }
            int24 base1 = _borrowBase(false);
            for (int24 j = 1; j <= 3; ++j) {
                (bool ok, LoanId id) = _borrowAt(carol, false, _reserve(false) / 500, base1 + j);
                if (ok) carols[n1++] = id;
            }
        }
        uint256 n0 = theBorrowerLoans.length;
        if (n0 < 2 || n1 == 0) {
            why = "the ladder of loans could not be opened";
            return false;
        }
        _late();
        if (guardMissed) {
            why = "the price guard could not be armed";
            return false;
        }
        _agingRates(true);
        _agingRates(false);
        bool all;
        for (uint256 i; i < 90 && !all; ++i) {
            uint256 step = FixedPointMathLib.min(_ageStep(true), _ageStep(false));
            if (step == 0) break;
            _nextBlock(step);
            LiquidationResult memory probe = _probe();
            all = probe.liquidatedTicks0 == n0 && probe.liquidatedTicks1 == n1 && !probe.parked0 && !probe.parked1;
        }
        if (!all) {
            why = "the loans never came due together";
            return false;
        }
        (uint256 p0, uint256 p1) = _p().previewReserves();
        uint256 snap = vm.snapshotState();
        vm.prank(dave);
        pair.stabilize();
        (uint256 a0, uint256 a1) = _p().getReserves();
        assertEq(p0, a0, "the preview announced the token0 reserve the liquidations leave");
        assertEq(p1, a1, "the preview announced the token1 reserve the liquidations leave");
        _assertAllDead(carols, n1, "by an action");
        (p0, p1) = _p().previewReserves();
        assertEq(p0, a0, "nothing is left pending on token0");
        assertEq(p1, a1, "nothing is left pending on token1");
        LiquidationResult memory r = _liquidate();
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, 0, "a liquidator finds nothing left");
        assertFalse(r.parked0 || r.parked1, "nothing is skipped");
        _check("all due, by an action");
        vm.revertToState(snap);
        _liquidate();
        (uint256 b0, uint256 b1) = _p().getReserves();
        assertEq(b0, a0, "a liquidator leaves the token0 reserve an action's own liquidation leaves");
        assertEq(b1, a1, "a liquidator leaves the token1 reserve an action's own liquidation leaves");
        _assertAllDead(carols, n1, "by a liquidator");
        vm.revertToState(snap);
        uint256 calls;
        do {
            vm.prank(dave);
            r = pair.liquidate(1);
            ++calls;
        } while ((r.parked0 || r.parked1) && calls < 40);
        (b0, b1) = _p().getReserves();
        assertFalse(r.parked0 || r.parked1, "one tick at a time ends with nothing skipped");
        _assertAllDead(carols, n1, "one tick at a time");
        assertApproxEqRel(b0, a0, 1e12, "one tick at a time leaves the same token0 reserve");
        assertApproxEqRel(b1, a1, 1e12, "one tick at a time leaves the same token1 reserve");
        console2.log("NUM|one tick at a time|calls, reserve0 gap, reserve1 gap", calls, _gap(b0, a0), _gap(b1, a1));
        _check("all due, one tick at a time");
        vm.revertToState(snap);
        _swapAs(dave, false, uint128(a0 / 5000));
        _assertAllDead(carols, n1, "by a swap");
        exercised_ = true;
    }

    function _crashBelow(uint256 breakBps, uint256 needBps, uint256 rounds) internal returns (bool crashed_) {
        uint256 spot0 = pair.spotWad();
        for (uint256 i; i < rounds; ++i) {
            if (pair.spotWad() * 10_000 <= spot0 * breakBps) break;
            if (!_otherSwap(uint128(_reserveIn(true) / 12), true)) break;
        }
        crashed_ = pair.spotWad() * 10_000 <= spot0 * needBps;
    }

    function _assertBobKeeps(uint256 valueBefore) internal view {
        if (bobOrder == 0) return;
        OrderValue memory v = _p().getOrderValue(bobOrder);
        if (v.yieldOutput + v.fixedOutput == 0) {
            assertGe(v.value, valueBefore, "Bob's lent order is worth no less");
        } else {
            console2.log(
                "NUM|bad debt|the crash reached Bob's order: resting value before, now, bought",
                valueBefore,
                v.value,
                v.yieldOutput
            );
        }
    }

    function _crash() internal returns (bool crashed_) {
        if (!knobs.penalty) return _crashBelow(7200, 8000, 14);
        uint256 covered = 10_000 * 10_000 / (10_000 + openingPenalty);
        crashed_ = _crashBelow(covered * 80 / 100, covered * 88 / 100, 24);
    }

    function _badDebtScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 100_000, 50_000);
        _baseRatios(false, 0, 30_000);
        uint256 reserve0 = _reserve(true);
        uint256 lentF = knobs.ratios && knobs.when == 1
            ? _lendUpTo(theLender, true, reserve0 / 20)
            : _lend(theLender, true, reserve0 / 20);
        if (lentF == 0) {
            why = "the lender's lend did not land";
            return false;
        }
        uint256 bobIn;
        {
            int24 far = _spotTick() - _ticksFor(knobs.penalty ? 0.9e18 : 0.5e18);
            for (int24 i; i < 6 && bobOrder == 0; ++i) {
                uint256 size = FixedPointMathLib.min(_availableLentOrder(far - i, true), reserve0 / 100);
                if (size > 10 * _minAmount(true)) (bobOrder, bobIn) = _placeAt(bob, true, size, far - i, true);
            }
        }
        (bool okC, LoanId carolId) = _borrowNear(carol, false, _reserve(false) / 400, 30);
        bool carolLent;
        if (okC) (carolLent,) = _toggleCollateral(carol, carolId, true);
        (bool ok, LoanId id) = _borrowNear(theBorrower, true, reserve0 / 100, 1);
        if (!ok) {
            why = "the borrower could not borrow";
            return false;
        }
        openingPenalty = _p().getLiquidationPenaltyBps();
        LoanInfo memory loan = _p().getLoan(id);
        _late();
        uint256[4] memory before = [
            _supplyValue(theLender, true),
            _index(true),
            bobOrder != 0 ? _p().getOrderValue(bobOrder).value : 0,
            carolLent ? _p().getLoan(carolId).collateralShares : 0
        ];
        if (!_crash()) {
            why = "the price could not be crashed far enough";
            return false;
        }
        _nextBlock(_p().getPriceDecay() + 1);
        Snapshot memory b;
        _take(b);
        LiquidationResult memory r = _liquidate();
        if (_active(id)) {
            why = r.parked0 ? "the liquidation was skipped" : "the loan did not come due";
            return false;
        }
        Snapshot memory a;
        _take(a);
        uint256 collateralValue = _value18(loan.collateral, false) * b.spot / 1e18;
        uint256 debtValue = _value18(loan.amount, true);
        if (collateralValue >= debtValue) {
            why = "the collateral still covered the debt";
            return false;
        }
        assertEq(a.reserve1 - b.reserve1, loan.collateral, "the LPs receive the whole collateral");
        assertGe(b.reserve0 - a.reserve0, loan.amount, "the LPs give the whole principal up");
        assertGe(_index(true), before[1], "the lenders' index does not go down");
        assertGe(_supplyValue(theLender, true), before[0], "the lender's lend is worth no less");
        _assertBobKeeps(before[2]);
        if (carolLent) {
            assertEq(_p().getLoan(carolId).collateralShares, before[3], "Carol's lent collateral keeps its shares");
        }
        _badDebtExits(lentF, bobIn, carolLent, carolId);
        _check("bad debt");
        console2.log(
            "NUM|bad debt|debt, collateral value at the spot, shortfall left to the LPs",
            debtValue,
            collateralValue,
            debtValue - collateralValue
        );
        exercised_ = true;
    }

    struct Deep {
        uint256 reserve0;
        uint256 lent;
        uint256 bobIn;
        uint256 bobPrincipal;
        uint256 borrowed;
        uint256 theLenderValue;
        uint256 index;
        uint256 bobValue;
        uint256 carolShares;
        bool carolLent;
        LoanId carolId;
        uint256 spot;
        uint256 worthBefore;
        uint256 worthCrashed;
    }

    function _borrowLadderDeep(uint256 target) internal returns (uint256 borrowed_) {
        uint256 minAmount = _minAmount(true);
        int24 base = _borrowBase(true);
        uint256 start = _borrowed(true);
        for (int24 j = 1; j < 80; ++j) {
            uint256 have = _borrowed(true) - start;
            if (have >= target) break;
            uint256 amount = FixedPointMathLib.min(target - have, _availableBorrow(base + j, true));
            for (uint256 k; k < 10 && amount > 2 * minAmount; ++k) {
                (bool ok,) = _borrowAt(theBorrower, true, amount, base + j);
                if (ok) break;
                amount /= 2;
            }
        }
        borrowed_ = _borrowed(true) - start;
    }

    function _lpWorthAt(uint256 spot) internal view returns (uint256 worth18_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        worth18_ = _value18(r0, true) + _value18(r1, false) * spot / 1e18;
    }

    function _deepSetup(Shape memory s, Deep memory d) internal returns (bool ok_) {
        _openFresh(s, 100_000, 50_000);
        _baseRatios(false, 0, 100_000);
        d.reserve0 = _reserve(true);
        d.lent = _lendUpTo(theLender, true, 20 * d.reserve0);
        if (d.lent == 0) {
            why = "nothing could be lent";
            return false;
        }
        {
            int24 far = _spotTick() - _ticksFor(0.9e18);
            for (int24 i; i < 6 && bobOrder == 0; ++i) {
                uint256 size = FixedPointMathLib.min(_availableLentOrder(far - i, true), d.reserve0 / 100);
                if (size > 10 * _minAmount(true)) (bobOrder, d.bobIn) = _placeAt(bob, true, size, far - i, true);
            }
        }
        (bool okC, LoanId carolId) = _borrowNear(carol, false, _reserve(false) / 400, 30);
        if (okC) (d.carolLent,) = _toggleCollateral(carol, carolId, true);
        d.carolId = carolId;
        d.borrowed = _borrowLadderDeep(FixedPointMathLib.min(_cap(true) * 9 / 10, 8 * d.reserve0));
        if (d.borrowed <= d.reserve0) {
            why = "the borrower could not borrow more than the LP reserve";
            return false;
        }
        openingPenalty = _p().getLiquidationPenaltyBps();
        _late();
        d.theLenderValue = _supplyValue(theLender, true);
        d.index = _index(true);
        if (bobOrder != 0) {
            OrderValue memory v = _p().getOrderValue(bobOrder);
            (d.bobValue, d.bobPrincipal) = (v.value, v.principal);
        }
        d.carolShares = d.carolLent ? _p().getLoan(carolId).collateralShares : 0;
        ok_ = true;
    }

    function _assertLendersKeepEverything(Deep memory d, string memory where) internal view {
        assertGe(_index(true), d.index, string.concat(where, ": the lenders' index does not go down"));
        assertGe(
            _supplyValue(theLender, true),
            d.theLenderValue,
            string.concat(where, ": the lender's lend is worth no less")
        );
        if (bobOrder != 0) {
            OrderValue memory v = _p().getOrderValue(bobOrder);
            if (v.principal == d.bobPrincipal) {
                assertGe(v.value, d.bobValue, string.concat(where, ": Bob's lent order is worth no less"));
            }
        }
        if (d.carolLent) {
            assertEq(
                _p().getLoan(d.carolId).collateralShares,
                d.carolShares,
                string.concat(where, ": Carol's lent collateral keeps its shares")
            );
        }
    }

    function _deepLiquidate(Deep memory d, string memory where) internal returns (LiquidationResult memory r_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        r_ = _liquidate();
        (uint256 a0, uint256 a1) = _p().getReserves();
        (uint256 buy,) = _p().getPriceBand();
        if (r_.liquidatedTicks1 == 0) {
            assertEq(a1 - r1, r_.totalCollateral1, string.concat(where, ": the LPs receive every seized collateral"));
        }
        r0 = r0 > a0 ? r0 : a0;
        uint256 seized18 = _value18(r_.totalCollateral1, false) * buy / 1e18;
        uint256 erased18 = _value18(r_.totalAmount0, true);
        console2.log(
            string.concat("NUM|deep|", where, ": prices liquidated, principal erased, LP reserve given up"),
            r_.liquidatedTicks0,
            r_.totalAmount0,
            r0 - a0
        );
        console2.log(
            string.concat("NUM|deep|", where, ": erased debt, seized collateral at the market (18 decimals), skipped"),
            erased18,
            seized18,
            r_.parked0
        );
        if (r0 - a0 < r_.totalAmount0) {
            console2.log(
                string.concat("NUM|deep|", where, ": principal the LP reserve could not give up"),
                r_.totalAmount0 - (r0 - a0)
            );
        }
        _assertLendersKeepEverything(d, where);
    }

    function _deepReport(Deep memory d, LiquidationResult memory r) internal view {
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint256 alive;
        uint256 alivePrincipal;
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_active(theBorrowerLoans[i])) continue;
            ++alive;
            alivePrincipal += _p().getLoan(theBorrowerLoans[i]).amount;
        }
        console2.log(
            "NUM|deep|LP reserve of the borrowed token at the start, lent, borrowed", d.reserve0, d.lent, d.borrowed
        );
        console2.log("NUM|deep|after the first liquidation: LP reserves, borrowed then collateral token", r0, r1);
        console2.log(
            "NUM|deep|LP worth in the borrowed token (18 decimals): before the crash, after it, after the liquidation",
            d.worthBefore,
            d.worthCrashed,
            _lpWorthAt(d.spot)
        );
        console2.log("NUM|deep|loans still open, their principal, skipped", alive, alivePrincipal, r.parked0);
        console2.log(
            "NUM|deep|tokens in the pair, borrowed total, borrowable",
            token0.balanceOf(address(pair)),
            _borrowed(true),
            _cap(true)
        );
        console2.log(string.concat("NUM|deep|backing surplus of the borrowed token|", vm.toString(_S(true))));
    }

    function _deepHeld(Deep memory d) internal {
        uint256 value = _supplyValue(theLender, true);
        uint256 most = _p().getMaxUnlendAssets(theLender, true);
        uint256 snap = vm.snapshotState();
        (bool out,) = _unlendAssets(theLender, true, value);
        vm.revertToState(snap);
        console2.log(
            "NUM|deep|held: the lender's lend, what he may take out now, his whole exit passes", value, most, out
        );
        assertEq(_supplyValue(theLender, true), value, "a refused exit leaves the lender's lend whole");
        _nextBlock(30 days);
        LiquidationResult memory r = _deepLiquidate(d, "a month later, the money not back");
        console2.log(
            "NUM|deep|a month later: the lender's lend, what he may take out, still skipped",
            _supplyValue(theLender, true),
            _p().getMaxUnlendAssets(theLender, true),
            r.parked0
        );
        vm.revertToState(snap);
        for (uint256 round; round < 12; ++round) {
            if (pair.spotWad() >= d.spot) break;
            if (!_otherSwap(uint128(d.reserve0 / 50), false)) break;
            r = _deepLiquidate(d, "after a swap brought the borrowed token back");
            if (!r.parked0) break;
        }
        console2.log(
            "NUM|deep|after the swaps: LP worth (18 decimals), the lender may take out, still skipped",
            _lpWorthAt(d.spot),
            _p().getMaxUnlendAssets(theLender, true),
            r.parked0
        );
        console2.log(string.concat("NUM|deep|after the swaps: backing surplus|", vm.toString(_S(true))));
        vm.revertToState(snap);
    }

    function _deepMoneyBack(Deep memory d) internal {
        uint256 repaid;
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_active(theBorrowerLoans[i])) continue;
            LoanInfo memory loan = _p().getLoan(theBorrowerLoans[i]);
            uint256 before = token1.balanceOf(theBorrower);
            (bool ok, bool success,,) = _repayTry(theBorrower, theBorrowerLoans[i], loan.amount, address(0), false);
            assertTrue(ok, "a repay is never refused, even with the LP reserve used up");
            if (!success) continue;
            assertEq(
                token1.balanceOf(theBorrower) - before, loan.collateral, "the plain collateral comes back in tokens"
            );
            ++repaid;
        }
        LiquidationResult memory r = _liquidate();
        assertFalse(r.parked0 || r.parked1, "once the money is back nothing is skipped any more");
        _assertLendersKeepEverything(d, "after the money came back");
        uint256 value = _supplyValue(theLender, true);
        uint256 before0 = token0.balanceOf(theLender);
        (bool out,) = _unlendAssets(theLender, true, value);
        assertTrue(out, "once the money is back the lender leaves whole");
        assertEq(token0.balanceOf(theLender) - before0, value, "paid in tokens");
        assertGe(value, d.lent, "the lender leaves with at least what he lent");
        _badDebtExits(d.lent, d.bobIn, d.carolLent, d.carolId);
        _check("deep bad debt, after the money came back");
        console2.log("NUM|deep|money back: loans repaid, the lender lent, the lender left with", repaid, d.lent, value);
    }

    function _deepBadDebtScenario(Shape memory s) internal returns (bool exercised_) {
        Deep memory d;
        if (!_deepSetup(s, d)) return false;
        d.worthBefore = _lpWorthAt(pair.spotWad());
        if (!_crash()) {
            why = "the price could not be crashed far enough";
            return false;
        }
        _nextBlock(_p().getPriceDecay() + 1);
        d.spot = pair.spotWad();
        d.worthCrashed = _lpWorthAt(d.spot);
        LiquidationResult memory r = _deepLiquidate(d, "first liquidation");
        if (r.liquidatedTicks0 == 0 && !r.parked0) {
            why = "no loan came due";
            return false;
        }
        _deepReport(d, r);
        _check("deep bad debt, after the first liquidation");
        if (r.parked0) _deepHeld(d);
        _deepMoneyBack(d);
        console2.log("REGIME|deep bad debt: the first liquidation left loans skipped", r.parked0);
        exercised_ = true;
    }

    function _badDebtExits(uint256 lentF, uint256 bobIn, bool carolLent, LoanId carolId) internal {
        uint256 value = _supplyValue(theLender, true);
        uint256 before0 = token0.balanceOf(theLender);
        (bool out,) = _unlendAssets(theLender, true, value);
        if (out) {
            assertEq(token0.balanceOf(theLender) - before0, value, "the lender is paid in tokens");
            assertGe(value, lentF, "the lender leaves with at least what he lent");
        }
        bool bobOut;
        if (bobOrder != 0) {
            OrderValue memory v = _p().getOrderValue(bobOrder);
            uint256 paid;
            (bobOut, paid,) = _cancel(bob, bobOrder, true);
            if (bobOut && v.fixedOutput + v.yieldOutput == 0) {
                assertGe(paid, bobIn, "Bob leaves with at least what he placed");
            }
        }
        bool carolOut;
        if (carolLent) {
            LoanInfo memory loan = _p().getLoan(carolId);
            before0 = token0.balanceOf(carol);
            bool success;
            (carolOut, success,,) = _repayTry(carol, carolId, loan.amount, address(0), true);
            if (carolOut && success) {
                assertGe(token0.balanceOf(carol) - before0, loan.collateral, "Carol gets her whole collateral back");
            }
        }
        console2.log("NUM|bad debt|left in tokens: the lender, Bob, Carol", out, bobOut, carolOut);
    }

    struct Lent {
        uint256 x;
        uint256 capFull;
        uint256 capAfter;
        uint256 step;
        uint128 debt;
        uint256 collateral;
        uint256 shares;
    }

    function _lentSetup(Shape memory s) internal returns (bool ok_, Lent memory f_) {
        _openFresh(s, 100_000, 50_000);
        _baseRatios(true, 100, 100_000);
        (ok_, carolLoan) = _borrowNear(carol, false, 50 * _unit(false), 1);
        if (!ok_) {
            why = "Carol could not borrow";
            return (false, f_);
        }
        (ok_,) = _toggleCollateral(carol, carolLoan, true);
        if (!ok_) {
            why = "Carol's collateral could not be lent";
            return (false, f_);
        }
        f_.x = _lent(true);
        if (_lend(theLender, true, f_.x) != f_.x) {
            why = "the lender's lend of the same size did not land";
            return (false, f_);
        }
        LoanInfo memory loan = _p().getLoan(carolLoan);
        (f_.debt, f_.collateral, f_.shares) = (loan.amount, loan.collateral, loan.collateralShares);
        f_.capFull = _cap(true);
        uint256 snap = vm.snapshotState();
        (ok_,) = _unlendAssets(theLender, true, f_.x);
        f_.capAfter = _cap(true);
        vm.revertToState(snap);
        f_.step = FixedPointMathLib.max(10 * _minAmount(true), f_.x / 50);
        ok_ = ok_ && f_.capAfter > f_.step;
        if (!ok_) why = "the exit limit could not be measured";
    }

    function _lentRelaxed(Lent memory f) internal returns (bool exercised_) {
        (bool ok,) = _borrowNear(theBorrower, true, FixedPointMathLib.max(f.x / 10, 20 * _minAmount(true)), 12);
        if (!ok) return false;
        _agingRates(true);
        _nextBlock(2 days);
        pair.updateState();
        if (!_quiet()) return false;
        uint256 value = _supplyValue(theLender, true);
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(theLender);
        (ok,) = _unlendAssets(theLender, true, value);
        uint256 gotF = token0.balanceOf(theLender) - before;
        vm.revertToState(snap);
        if (!ok) return false;
        before = token0.balanceOf(carol);
        (bool okC, bool success,,) = _repayTry(carol, carolLoan, f.debt, address(0), false);
        uint256 gotC = token0.balanceOf(carol) - before;
        assertTrue(okC && success, "relaxed pool: Carol's repay passes");
        assertGe(gotF, f.x, "relaxed pool: the lender leaves with at least what he lent");
        if (!knobs.rates) assertGt(gotF, f.x, "relaxed pool: the lender leaves with interest");
        assertApproxEqAbs(gotC, gotF, 2, "relaxed pool: Carol's collateral pays what the lender's unlend pays");
        assertEq(_supplyShares(carol, true), 0, "relaxed pool: Carol is handed no share");
        _check("lent collateral, relaxed");
        console2.log("NUM|lent collateral|relaxed: lent, Carol paid, the lender paid", f.x, gotC, gotF);
        exercised_ = true;
    }

    function _lentOnTheLimit(Lent memory f) internal {
        assertEq(_borrowed(true), f.capAfter, "the debt sits on what stays borrowable after one exit");
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(theLender);
        (bool ok,) = _unlendAssets(theLender, true, f.x);
        assertTrue(ok, "on the limit: the lender's unlend passes");
        uint256 gotF = token0.balanceOf(theLender) - before;
        uint256 capF = _cap(true);
        vm.revertToState(snap);
        before = token0.balanceOf(carol);
        (bool okC, bool success,,) = _repayTry(carol, carolLoan, f.debt, address(0), false);
        assertTrue(okC && success, "on the limit: Carol's repay passes");
        uint256 gotC = token0.balanceOf(carol) - before;
        assertEq(gotC, f.collateral, "on the limit: the whole collateral leaves in tokens");
        assertApproxEqAbs(gotC, gotF, 2, "on the limit: the same tokens as the lender's unlend");
        assertEq(_supplyShares(carol, true), 0, "on the limit: no share is created");
        assertEq(_cap(true), capF, "on the limit: the same borrowable is given back as by the unlend");
        _check("lent collateral, on the limit");
        console2.log(
            "NUM|lent collateral|on the limit: Carol paid, the lender paid, borrowable after", gotC, gotF, capF
        );
        vm.revertToState(snap);
    }

    function _lentPastTheLimit(Lent memory f) internal {
        uint256[4] memory theLenderSide;
        {
            (bool out, bytes4 err) = _unlendAssets(theLender, true, f.x);
            assertFalse(out, "past the limit: the lender's unlend is refused");
            assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "refused by the exit rule");
            theLenderSide = [
                _supplyShares(theLender, true),
                _supplyValue(theLender, true),
                _p().getMaxUnlendAssets(theLender, true),
                _cap(true)
            ];
            assertGt(theLenderSide[2], 0, "past the limit: the lender can still leave in part");
        }
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(carol);
        (bool ok, bool success,,) = _repayTry(carol, carolLoan, f.debt, address(0), false);
        assertTrue(ok && success, "past the limit: Carol's repay still passes");
        assertEq(token0.balanceOf(carol), before, "past the limit: no collateral token is paid");
        assertEq(_supplyShares(carol, true), f.shares, "past the limit: Carol holds her collateral's shares as a lend");
        assertEq(_supplyShares(carol, true), theLenderSide[0], "the same shares as the lender kept");
        assertApproxEqAbs(_supplyValue(carol, true), f.collateral, 2, "shares worth the collateral returned");
        assertApproxEqAbs(_supplyValue(carol, true), theLenderSide[1], 2, "worth what the lender kept");
        assertApproxEqAbs(_cap(true), theLenderSide[3], 2, "past the limit: the borrowable does not move");
        assertEq(_p().getMaxUnlendAssets(carol, true), theLenderSide[2], "Carol can now leave in part like the lender");
        _check("lent collateral, past the limit");
        console2.log(
            "NUM|lent collateral|past the limit: collateral, value of Carol's shares, value the lender kept",
            f.collateral,
            _supplyValue(carol, true),
            theLenderSide[1]
        );
        vm.revertToState(snap);
        bytes4 err2;
        (ok,,, err2) = _repayTry(carol, carolLoan, f.debt, address(0), true);
        assertFalse(ok, "past the limit: a repay that demands tokens is refused");
        assertEq(err2, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "refused by the exit rule");
        _lentHalf(f, "past the limit");
        vm.revertToState(snap);
    }

    function _lentHalf(Lent memory f, string memory where) internal returns (bool inShares_) {
        uint256 before = token0.balanceOf(carol);
        (bool ok, bool success,,) = _repayTry(carol, carolLoan, f.debt / 2, address(0), false);
        assertTrue(ok && success, string.concat(where, ": Carol's partial repay passes"));
        uint256 tokens = token0.balanceOf(carol) - before;
        uint256 shares = _supplyShares(carol, true);
        uint256 released = f.collateral - _p().getLoan(carolLoan).collateral;
        assertTrue((tokens == 0) != (shares == 0), string.concat(where, ": tokens or shares, never both"));
        if (tokens != 0) {
            assertApproxEqAbs(tokens, released, 2, string.concat(where, ": the slice leaves whole in tokens"));
        } else {
            assertApproxEqAbs(
                _supplyValue(carol, true), released, 2, string.concat(where, ": the slice whole in shares")
            );
        }
        inShares_ = tokens == 0;
        console2.log(
            string.concat("NUM|lent collateral|half repay ", where, ": released, tokens, shares"),
            released,
            tokens,
            shares
        );
    }

    function _lentCollateralRepayScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Lent memory f) = _lentSetup(s);
        if (!ok) return false;
        uint256 start = vm.snapshotState();
        bool relaxed = _lentRelaxed(f);
        vm.revertToState(start);
        _borrowLadder(true, f.capAfter - f.step);
        if (_borrowed(true) != f.capAfter - f.step) {
            why = "the debt could not be laid just under the limit";
            return false;
        }
        uint256 under = vm.snapshotState();
        if (knobs.when == 2) {
            _late();
            bool inTokens = _lentCompare(f, "after the settings changed");
            console2.log("SIDES|lent collateral: relaxed, paid in tokens after the change", relaxed, inTokens);
            return true;
        }
        (ok,) = _borrowNear(theBorrower, true, f.step, 1);
        if (!ok) {
            why = "the last loan to the limit did not land";
            return false;
        }
        if (f.capFull == f.capAfter) {
            assertTrue(_lentCompare(f, "on the limit, an exit using up no margin"), "paid in tokens on the limit");
            console2.log("SIDES|lent collateral: relaxed, the lent part adds no borrowable", relaxed, true);
            return true;
        }
        _lentOnTheLimit(f);
        vm.revertToState(under);
        (ok,) = _borrowNear(theBorrower, true, f.step + 1, 1);
        if (!ok) {
            why = "the last loan past the limit did not land";
            return false;
        }
        _lentPastTheLimit(f);
        vm.revertToState(under);
        _borrowLadder(true, f.capFull - f.capAfter);
        uint256 far = vm.snapshotState();
        (bool halfOut,) = _unlendAssets(theLender, true, f.x / 2);
        vm.revertToState(far);
        assertEq(
            _lentHalf(f, "far past the limit"),
            !halfOut,
            "far past the limit: the half leaves in shares exactly when a lend of that size may not leave"
        );
        console2.log("SIDES|lent collateral: relaxed, far past the limit in shares", relaxed, !halfOut);
        exercised_ = true;
    }

    struct Lump {
        uint256 reserve0;
        uint256 lent;
        int24 tick;
        uint256 principal;
        uint256 collateral;
        uint256 theLenderValue;
        uint256 index;
        uint256 spot;
    }

    function _lumpLoad(Lump memory l) internal returns (bool ok_) {
        int24 base = _borrowBase(true);
        uint256 piece = l.reserve0 / 12;
        bool found;
        for (int24 j = 1; j < 40 && !found; ++j) {
            if (_availableBorrow(base + j, true) < 11 * piece) continue;
            (found,) = _borrowAt(theBorrower, true, piece, base + j);
            if (found) l.tick = base + j;
        }
        if (!found) {
            why = "no single price admits a debt the size of the LP reserve";
            return false;
        }
        for (uint256 i; i < 14; ++i) {
            if (_availableBorrow(l.tick, true) < piece) break;
            _borrowAt(theBorrower, true, piece, l.tick);
        }
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            LoanInfo memory loan = _p().getLoan(theBorrowerLoans[i]);
            l.principal += loan.amount;
            l.collateral += loan.collateral;
        }
        ok_ = l.principal * 10 > l.reserve0 * 9;
        if (!ok_) why = "the price could not be loaded up to the LP reserve";
    }

    function _lumpDue() internal returns (bool due_) {
        uint256 snap = vm.snapshotState();
        _nextBlock(_p().getPriceDecay() + 1);
        LiquidationResult memory r = _liquidate();
        due_ = r.parked0 || r.liquidatedTicks0 != 0;
        vm.revertToState(snap);
    }

    function _lumpCrash() internal returns (bool due_) {
        for (uint256 i; i < 24 && !due_; ++i) {
            if (!_otherSwap(uint128(_reserveIn(true) / 12), true)) break;
            due_ = _lumpDue();
        }
        if (!due_) return false;
        for (uint256 i; i < 2; ++i) {
            if (!_otherSwap(uint128(_reserveIn(true) / 12), true)) break;
        }
    }

    function _lumpHeld(Lump memory l) internal {
        (uint256 buy,) = _p().getPriceBand();
        console2.log(
            "NUM|one price|debt on the price, its collateral at the market (18 decimals)",
            _value18(l.principal, true),
            _value18(l.collateral, false) * buy / 1e18
        );
        uint256 value = _supplyValue(theLender, true);
        uint256 snap = vm.snapshotState();
        (bool out,) = _unlendAssets(theLender, true, value);
        vm.revertToState(snap);
        console2.log(
            "NUM|one price|the lender's lend, what he may take out, his whole exit passes",
            value,
            _p().getMaxUnlendAssets(theLender, true),
            out
        );
        console2.log(
            "NUM|one price|tokens in the pair, borrowed total, borrowable",
            token0.balanceOf(address(pair)),
            _borrowed(true),
            _cap(true)
        );
        bool swapped = _otherSwap(uint128(l.principal), false);
        LiquidationResult memory r = _liquidate();
        console2.log(
            "NUM|one price|after a swap brought the debt's size in the borrowed token: LP reserve, prices liquidated, skipped",
            _reserve(true),
            r.liquidatedTicks0,
            r.parked0
        );
        console2.log(
            "NUM|one price|that swap landed; pool price after it, market price", swapped, pair.spotWad(), l.spot
        );
        assertGe(_index(true), l.index, "the lenders' index does not go down");
        assertGe(_supplyValue(theLender, true), l.theLenderValue, "the lender's lend is worth no less");
        vm.revertToState(snap);
        _nextBlock(30 days);
        r = _liquidate();
        console2.log(
            "NUM|one price|a month later: LP reserve, what the lender may take out, skipped",
            _reserve(true),
            _p().getMaxUnlendAssets(theLender, true),
            r.parked0
        );
        console2.log(
            "NUM|one price|a month later: the lender's lend, prices liquidated",
            _supplyValue(theLender, true),
            r.liquidatedTicks0
        );
        assertGe(_supplyValue(theLender, true), l.theLenderValue, "a month later the lender's lend is worth no less");
        vm.revertToState(snap);
    }

    function _oversizedPriceScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 100_000, 50_000);
        _baseRatios(true, 1000, PairConstants.MAX_LEND_FACTOR_BPS);
        if (!(knobs.ratios && knobs.when == 1)) factory.setLendBorrowBps(10_000, _pairList());
        Lump memory l;
        l.reserve0 = _reserve(true);
        l.lent = _lendUpTo(theLender, true, 20 * l.reserve0);
        if (l.lent == 0) {
            why = "nothing could be lent";
            return false;
        }
        if (!_lumpLoad(l)) return false;
        _late();
        (l.theLenderValue, l.index) = (_supplyValue(theLender, true), _index(true));
        if (!_lumpCrash()) {
            why = "the price could not be pushed past the loaded price";
            return false;
        }
        _nextBlock(_p().getPriceDecay() + 1);
        l.spot = pair.spotWad();
        (uint256 r0, uint256 r1) = _p().getReserves();
        LiquidationResult memory r = _liquidate();
        (uint256 a0, uint256 a1) = _p().getReserves();
        console2.log(
            "NUM|one price|LP reserve of the borrowed token, debt on the one price, lent", r0, l.principal, l.lent
        );
        console2.log("NUM|one price|prices liquidated, skipped, LP reserve after", r.liquidatedTicks0, r.parked0, a0);
        assertGe(_index(true), l.index, "the lenders' index does not go down");
        assertGe(_supplyValue(theLender, true), l.theLenderValue, "the lender's lend is worth no less");
        _check("one price past the LP reserve");
        bool nobody = r.parked0 && r.liquidatedTicks0 == 0;
        if (nobody) {
            assertEq(a0, r0, "a price the LP reserve cannot absorb is not liquidated: the LPs give nothing");
            assertEq(a1, r1, "and the LPs receive nothing");
            _lumpHeld(l);
        }
        console2.log("REGIME|one price: the bad debt is carried by nobody, everybody waits", nobody);
        exercised_ = l.principal > r0;
        if (!exercised_) {
            why = "after the crash the LP reserve still covered the price";
            return false;
        }
        Deep memory d;
        (d.lent, d.theLenderValue, d.index) = (l.lent, l.theLenderValue, l.index);
        _deepMoneyBack(d);
    }

    function _lentCompare(Lent memory f, string memory where) internal returns (bool cash_) {
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(theLender);
        (bool okF, bytes4 errF) = _unlendAssets(theLender, true, f.x);
        uint256 gotF = token0.balanceOf(theLender) - before;
        uint256 capF = _cap(true);
        vm.revertToState(snap);
        uint256[3] memory kept = [_supplyShares(theLender, true), _supplyValue(theLender, true), _cap(true)];
        before = token0.balanceOf(carol);
        {
            (bool okC, bool success,,) = _repayTry(carol, carolLoan, f.debt, address(0), false);
            assertTrue(okC && success, string.concat(where, ": Carol's repay passes"));
        }
        uint256 gotC = token0.balanceOf(carol) - before;
        uint256 sharesC = _supplyShares(carol, true);
        assertTrue((gotC == 0) != (sharesC == 0), string.concat(where, ": tokens or shares, never both"));
        cash_ = gotC != 0;
        assertEq(cash_, okF, string.concat(where, ": Carol is paid in tokens exactly when the lender's unlend passes"));
        if (cash_) {
            assertApproxEqAbs(gotC, gotF, 2, string.concat(where, ": the same tokens as the lender's unlend"));
            assertEq(_cap(true), capF, string.concat(where, ": the same borrowable left as by the unlend"));
        } else {
            assertEq(sharesC, f.shares, string.concat(where, ": Carol holds her collateral's shares as a lend"));
            assertEq(sharesC, kept[0], string.concat(where, ": the same shares as the lender kept"));
            assertApproxEqAbs(
                _supplyValue(carol, true), kept[1], 2, string.concat(where, ": worth what the lender kept")
            );
            assertApproxEqAbs(_cap(true), kept[2], 2, string.concat(where, ": the borrowable does not move"));
        }
        _check(where);
        console2.log(
            string.concat("NUM|lent collateral|", where, ": paid in tokens, Carol's tokens, the lender's tokens"),
            cash_,
            gotC,
            gotF
        );
        console2.log(
            string.concat("NUM|lent collateral|", where, ": borrowed, borrowable before, the lender's refusal"),
            _borrowed(true),
            kept[2],
            uint256(uint32(errF))
        );
        vm.revertToState(snap);
    }

    function _settingName(uint256 e) internal pure returns (string memory name_) {
        string[17] memory names = [
            "both borrow ratios at 0",
            "both borrow ratios and the lend factor at their maximum",
            "lend factor at 0",
            "penalty at its maximum",
            "penalty and swap fees at their minimum",
            "swap fees just under the maximum penalty",
            "interest rate at its maximum, protocol share at its maximum",
            "interest rate at 0",
            "band delay at its minimum",
            "band delay at its maximum",
            "tick buffer far beyond every open loan",
            "price guard at its minimum",
            "minimum loan size far above every open loan",
            "opening fee at its maximum",
            "per-price borrow caps at 0",
            "lent order factor at 0 and one tick filled per swap",
            "burn fee at its maximum, one-tick ranges, a new capacity model, another fee collector, repeg at its floor"
        ];
        name_ = names[e];
    }

    function _setExtreme(uint256 e) internal {
        IUniPoolPair[] memory list = _pairList();
        delete knobs;
        knobs.when = 2;
        if (e == 0) {
            (knobs.ratios, knobs.lendFactorBps) = (true, _p().getLendFactor(true));
        } else if (e == 1) {
            knobs.ratios = true;
            (knobs.borrowLimitBps, knobs.lendBorrowBps) = (9999, 10_000);
            knobs.lendFactorBps = PairConstants.MAX_LEND_FACTOR_BPS;
        } else if (e == 2) {
            knobs.ratios = true;
            (knobs.borrowLimitBps, knobs.lendBorrowBps) = (_p().getBorrowLimitBps(), _p().getLendBorrowBps());
        } else if (e == 3) {
            (knobs.penalty, knobs.penaltyBps) = (true, FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS);
        } else if (e == 4) {
            (knobs.penalty, knobs.penaltyBps, knobs.fees) = (true, 1, true);
            (knobs.lpFeePips, knobs.utilizationKinkBps) = (FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 10_000);
        } else if (e == 5) {
            (knobs.penalty, knobs.penaltyBps, knobs.fees) = (true, FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, true);
            (knobs.lpFeePips, knobs.protocolFeePips, knobs.utilizationKinkBps) = (300_000, 99_999, 10_000);
            (knobs.makerLentPips, knobs.makerPlainPips) = (1_000_000, 1_000_000);
        } else if (e == 6) {
            knobs.rates = true;
            (knobs.protocolInterestPips, knobs.optimalPointBps) =
            (FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS, 9999);
            knobs.rateBaseBps = FactoryConstants.MAX_INTEREST_RATE_BPS;
        } else if (e == 7) {
            (knobs.rates, knobs.optimalPointBps) = (true, 1);
        } else if (e == 8 || e == 9) {
            knobs.band = true;
            knobs.priceDecay = e == 8 ? 1 : FactoryConstants.MAX_PRICE_DECAY;
            (knobs.toleranceBps, knobs.tickBuffer) = (type(uint16).max, _p().getTickBuffer());
        } else if (e == 10) {
            knobs.band = true;
            (knobs.priceDecay, knobs.toleranceBps, knobs.tickBuffer) = (_p().getPriceDecay(), type(uint16).max, 20_000);
        } else if (e == 11) {
            knobs.band = true;
            knobs.priceDecay = _p().getPriceDecay();
            knobs.toleranceBps = FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS;
            knobs.tickBuffer = _p().getTickBuffer();
        }
        _late();
        if (e == 12) {
            factory.setMinTokenAmount(true, uint128(_reserve(true)), list);
            factory.setMinTokenAmount(false, uint128(_reserve(false)), list);
        } else if (e == 13) {
            factory.setProtocolLoanFeePips(FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS, _bothSides());
        } else if (e == 14) {
            factory.setMaxBorrowPerTickAndRange(0, 0, list);
        } else if (e == 15) {
            factory.setLentOrderFactor(0, list);
            factory.setFillTicks(1, 1, list);
        } else if (e == 16) {
            (uint24 lp, uint24 protocol,) = _p().getFeesPips();
            factory.setFees(lp, protocol, FactoryConstants.MAX_BURN_FEE_PIPS, 0, 0, 0, 0, list);
            factory.setTickRangeSize(1, list);
            factory.setCapacityModel(address(deployUniPoolCapacityModelCurve()), list);
            factory.setFeeCollector(dave, list);
            factory.setRepegParams(1, 1, 1, list);
        }
    }

    function _assertRepaysPass(LoanId[3] memory ids, string memory where) internal {
        uint256 shares = _supplyShares(theBorrower, true) + _supplyShares(theBorrower, false);
        for (uint256 i; i < 3; ++i) {
            if (i == 1) _assertPartialAgainstTheMinimum(ids[i], _p().getLoan(ids[i]).amount / 2, where);
            LoanInfo memory loan = _p().getLoan(ids[i]);
            (, uint256 got) = _repayMeasured(ids[i], loan.amount);
            assertEq(
                got, loan.collateral, string.concat(where, ": a full repay returns the whole collateral in tokens")
            );
            assertFalse(_active(ids[i]), string.concat(where, ": the loan is closed"));
        }
        assertEq(
            _supplyShares(theBorrower, true) + _supplyShares(theBorrower, false),
            shares,
            string.concat(where, ": no share is handed for a plain collateral")
        );
        _check(where);
    }

    function _everySettingSetup(Shape memory s) internal returns (bool ok_, LoanId[3] memory ids_) {
        _openSeasoned(s);
        _setLendFactor(false, 30_000);
        _lendUpTo(theLender, false, _reserve(false) / 5);
        bool[3] memory opened;
        (opened[0], ids_[0]) = _borrowNear(theBorrower, true, _reserve(true) / 300, 3);
        (opened[1], ids_[1]) = _borrowNear(theBorrower, true, _reserve(true) / 300, 5);
        (opened[2], ids_[2]) = _borrowNear(theBorrower, false, _reserve(false) / 300, 3);
        if (!opened[0] || !opened[1] || !opened[2]) {
            why = "the three loans could not be opened";
            return (false, ids_);
        }
        uint256 minAmount = _minAmount(false);
        int24 base = _borrowBase(false);
        for (int24 j = 8; j < 60; ++j) {
            uint256 amount = _availableBorrow(base + j, false);
            if (amount > 2 * minAmount) _borrowAt(carol, false, amount, base + j);
        }
        _nextBlock(1 days);
        pair.updateState();
        ok_ = _quiet();
        if (!ok_) why = "a liquidation is pending";
        console2.log(
            "NUM|every setting|collateral token: LP reserve, borrowed by others, borrowable",
            _reserve(false),
            _borrowed(false),
            _cap(false)
        );
    }

    function _everySettingScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, LoanId[3] memory ids) = _everySettingSetup(s);
        if (!ok) return false;
        uint256 ran;
        for (uint256 e; e < 17; ++e) {
            uint256 snap = vm.snapshotState();
            _setExtreme(e);
            if (guardMissed) {
                console2.log(string.concat("SETTING-SKIPPED|", _settingName(e), "|the price guard could not be armed"));
            } else {
                _assertRepaysPass(ids, _settingName(e));
                ++ran;
            }
            vm.revertToState(snap);
        }
        console2.log("NUM|every setting|settings under which the three loans were repaid", ran);
        exercised_ = ran >= 16;
        if (!exercised_) why = "too few settings could be set";
    }

    function _everySettingAtOnceScenario(Shape memory s) internal returns (bool exercised_) {
        Knobs memory drawn = knobs;
        delete knobs;
        (bool ok, LoanId[3] memory ids) = _everySettingSetup(s);
        if (!ok) return false;
        knobs = drawn;
        knobs.when = 2;
        _late();
        if (guardMissed) {
            why = "the price guard could not be armed";
            return false;
        }
        _assertRepaysPass(ids, "every setting drawn at once");
        exercised_ = true;
    }

    function _minimumFloor(bool isToken0) internal view returns (uint256 floor_) {
        floor_ = FixedPointMathLib.max(FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS, _unit(isToken0) / 1e6);
    }

    function _assertPartialAgainstTheMinimum(LoanId id, uint128 amount, string memory where)
        internal
        returns (bool passed_)
    {
        LoanInfo memory loan = _p().getLoan(id);
        uint256 minimum = _minAmount(loan.isToken0);
        MockERC20Flex collateral = loan.isToken0 ? token1 : token0;
        uint256 before = collateral.balanceOf(theBorrower);
        (bool ok, bool success,, bytes4 err) = _repayTry(theBorrower, id, amount, address(0), false);
        passed_ = ok && success;
        assertEq(
            passed_,
            loan.amount - amount >= minimum,
            string.concat(where, ": a partial repay passes exactly when what is left is at least the minimum loan")
        );
        if (!passed_) {
            assertEq(
                err,
                IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector,
                string.concat(where, ": refused by the minimum loan size")
            );
            return false;
        }
        LoanInfo memory left = _p().getLoan(id);
        uint256 released = loan.collateral - left.collateral;
        uint256 principal = loan.amount - left.amount;
        assertEq(collateral.balanceOf(theBorrower) - before, released, string.concat(where, ": the tokens received"));
        assertLe(released * loan.amount, uint256(loan.collateral) * principal, string.concat(where, ": never more"));
        assertGt(
            (released + 1) * loan.amount,
            uint256(loan.collateral) * (principal - 1),
            string.concat(where, ": the same share of the collateral, short by at most one unit of debt")
        );
    }

    function _minimumSide(bool side, uint256 seed) internal returns (bool exercised_) {
        (bool ok, LoanId id) = _borrowNear(theBorrower, side, _reserve(side) / 300, 3);
        if (!ok) return false;
        _late();
        _nextBlock(1 days);
        pair.updateState();
        if (!_quiet()) return false;
        uint256 amount = _p().getLoan(id).amount;
        uint256 floor = _minimumFloor(side);
        uint256[5] memory minimums = [floor, _minAmount(side), amount * 3 / 4 + 1, amount + 1, amount * 10];
        uint128[3] memory slices = [uint128(amount / 8), uint128(amount / 4), uint128(amount / 10 * 9)];
        if (seed != 0) {
            minimums[0] = bound(seed, floor, amount * 20);
            slices[0] = uint128(bound(seed >> 128, amount / 1000, amount - amount / 1000));
        }
        uint256 passed;
        uint256 tried;
        for (uint256 m; m < (seed != 0 ? 1 : 5); ++m) {
            uint256 snap = vm.snapshotState();
            passed += _minimumRound(id, minimums[m], slices, seed != 0 ? 1 : 3);
            tried += seed != 0 ? 1 : 3;
            vm.revertToState(snap);
        }
        console2.log(
            side ? "NUM|minimum|long: partial repays passed, tried" : "NUM|minimum|short: partial repays passed, tried",
            passed,
            tried
        );
        exercised_ = true;
    }

    function _minimumRound(LoanId id, uint256 minimum, uint128[3] memory slices, uint256 count)
        internal
        returns (uint256 passed_)
    {
        LoanInfo memory loan = _p().getLoan(id);
        factory.setMinTokenAmount(loan.isToken0, uint128(minimum), _pairList());
        for (uint256 k; k < count; ++k) {
            uint256 inner = vm.snapshotState();
            if (_assertPartialAgainstTheMinimum(id, slices[k], "minimum loan size changed after the opening")) {
                ++passed_;
            }
            vm.revertToState(inner);
        }
        (, uint256 got) = _repayMeasured(id, loan.amount);
        assertEq(got, loan.collateral, "whatever the minimum, a full repay returns the whole collateral");
        _check("minimum loan size");
    }

    function _minimumScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        uint256 seed = minimumSeed;
        uint256 snap = vm.snapshotState();
        bool long = _minimumSide(true, seed);
        vm.revertToState(snap);
        bool short = _minimumSide(false, seed);
        exercised_ = long || short;
        if (!exercised_) why = "no loan could be opened";
    }

    function _readPool(bool side, uint256 spot) internal view returns (PoolRead memory p_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        (p_.reservePending, p_.reserveOther) = side ? (r0, r1) : (r1, r0);
        (p_.surplusPending, p_.surplusOther) = (_S(side), _S(!side));
        p_.coverPending = p_.surplusPending - int256(_credit(side));
        p_.coverOther = p_.surplusOther - int256(_credit(!side));
        p_.borrowedPending = _borrowed(side);
        p_.frontPending = _p().getFrontedYield(side);
        (uint256 f0, uint256 f1) = _p().getAccumulatedProtocolFees();
        (p_.feePending, p_.feeOther) = side ? (f0, f1) : (f1, f0);
        (,,,,, p_.owedPending) = _p().getSideLedger(side);
        (,,,,, p_.owedOther) = _p().getSideLedger(!side);
        p_.lpSupply = lpOf(address(pair)).totalSupply();
        p_.spot = spot;
        p_.worth = _value18(r0, true) + _value18(r1, false) * spot / 1e18;
        p_.dueDebt = _dueDebt(side);
    }

    function _dueDebt(bool side) internal view returns (uint256 due_) {
        uint256 multiplier = _multiplierNow(side);
        uint256 spot = pair.spotWad();
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_active(theBorrowerLoans[i])) continue;
            LoanInfo memory loan = _p().getLoan(theBorrowerLoans[i]);
            (uint256 lagging, uint256 loanPrice) = _laggingAgainstTheLoan(loan, multiplier);
            if (side ? (lagging >= loanPrice || spot >= loanPrice) : (lagging <= loanPrice || spot <= loanPrice)) {
                break;
            }
            due_ += loan.amount;
        }
    }

    function _advanced(PoolRead memory p) internal pure returns (uint256 advanced_) {
        advanced_ = p.frontPending > 0 ? uint256(p.frontPending) : 0;
    }

    function _uncovered(PoolRead memory p) internal pure returns (uint256 uncovered_) {
        uncovered_ = FixedPointMathLib.zeroFloorSub(p.borrowedPending + _advanced(p), p.reservePending);
    }

    function _assertTheFeeJoinsTheTokenBrought(Filled memory f, PoolRead memory b, PoolRead memory a, bool out)
        internal
        view
    {
        uint256 gain = out ? a.reserveOther - b.reserveOther : a.reservePending - b.reservePending;
        uint256 protocol = out ? a.feeOther - b.feeOther : a.feePending - b.feePending;
        uint256 makers = out ? a.owedOther - b.owedOther : a.owedPending - b.owedPending;
        int256 dust = out ? a.surplusOther - b.surplusOther : a.surplusPending - b.surplusPending;
        assertGe(dust, 0, "the token brought is no shorter of backing");
        assertEq(
            makers + gain + protocol + uint256(dust),
            f.used,
            "what the taker brings goes to the makers, to the LP reserve and to the protocol, the rounding to the pool"
        );
        if (knobs.when != 0 || f.used < 5e6) return;
        assertEq(gain * 1e6 / f.used, 42_500, "4.25% of what the taker brings joins the LP reserve of that token");
        assertEq((gain + protocol) * 1e6 / f.used, 50_000, "the taker pays the 5% fee of a swap");
    }

    function _fillAs(bool isToken0Out, int24 tick, uint256 amountIn) internal returns (Filled memory f_) {
        FillTickParams memory fp = FillTickParams({
            isToken0Out: isToken0Out, tick: tick, amountIn: uint128(amountIn), amountOut: 0, to: dave
        });
        vm.startPrank(dave);
        try pair.fillTick(fp) returns (uint128 out, uint128 used) {
            (f_.ok, f_.out, f_.used) = (true, out, used);
        } catch (bytes memory reason) {
            f_.err = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _assertNotDegraded(PoolRead memory b, PoolRead memory a, bool takesPendingOut) internal pure {
        assertGe(
            a.reservePending, b.reservePending, "the reserve of the token whose liquidation is skipped does not fall"
        );
        assertGe(a.reserveOther, b.reserveOther, "the other reserve does not fall");
        assertEq(a.borrowedPending, b.borrowedPending, "the fill adds no debt");
        assertLe(_advanced(a), _advanced(b), "the pool advances nothing on the side whose liquidation is skipped");
        assertLe(_uncovered(a), _uncovered(b), "the debt the reserve does not cover does not grow");
        assertGe(a.coverPending, b.coverPending, "past what it holds for its lenders, the pending token is no shorter");
        assertGe(a.coverOther, b.coverOther, "past what it holds for its lenders, the other token is no shorter");
        assertLe(a.dueDebt, b.dueDebt, "the debt whose liquidation is skipped does not grow");
        assertEq(a.lpSupply, b.lpSupply, "no liquidity share is minted or burned");
        assertGe(a.worth, b.worth, "the liquidity providers' reserves are worth no less");
        if (takesPendingOut) {
            assertEq(
                a.reservePending, b.reservePending, "the token taken out comes from the order, not from the reserve"
            );
            assertEq(a.feePending, b.feePending, "no fee is taken in the token taken out");
            assertGe(a.feeOther, b.feeOther, "the protocol's fee is taken in the token brought");
        } else {
            assertEq(a.reserveOther, b.reserveOther, "the token taken out comes from the order, not from the reserve");
            assertEq(a.feeOther, b.feeOther, "no fee is taken in the token taken out");
            assertGe(a.feePending, b.feePending, "the protocol's fee is taken in the token brought");
        }
    }

    function _kindName(uint256 kind) internal pure returns (string memory name_) {
        name_ = kind == 0 ? "plain order" : kind == 1 ? "liquidity order" : "lent order";
    }

    function _fillName(Shape memory s, bool takesPendingOut, uint256 kind) internal view returns (string memory name_) {
        name_ = string.concat(
            _shapeName(s),
            pendingSide ? "|token0 pending" : "|token1 pending",
            takesPendingOut ? "|takes it out|" : "|brings it|",
            _kindName(kind)
        );
    }

    function _logFill(string memory name, Filled memory f, PoolRead memory b, PoolRead memory a, bool takesPendingOut)
        internal
        view
    {
        string memory line = string.concat("FILL-SKIPPED|", name, "|brought, taken out ", vm.toString(f.used));
        line = string.concat(line, " ", vm.toString(f.out), "|gain of the reserve of the token brought ");
        line = string.concat(
            line,
            vm.toString(takesPendingOut ? a.reserveOther - b.reserveOther : a.reservePending - b.reservePending),
            "|protocol fee ",
            vm.toString(takesPendingOut ? a.feeOther - b.feeOther : a.feePending - b.feePending)
        );
        line = string.concat(
            line,
            "|kept for the makers ",
            vm.toString(
                takesPendingOut
                    ? int256(a.owedOther) - int256(b.owedOther)
                    : int256(a.owedPending) - int256(b.owedPending)
            )
        );
        line = string.concat(
            line,
            "|change of the backing surplus, pending token then other ",
            vm.toString(a.surplusPending - b.surplusPending),
            " ",
            vm.toString(a.surplusOther - b.surplusOther)
        );
        line = string.concat(
            line,
            "|debt whose liquidation is skipped, before then after ",
            vm.toString(b.dueDebt),
            " ",
            vm.toString(a.dueDebt)
        );
        console2.log(
            string.concat(
                line,
                "|prepaid interest held on the pending side, before then after ",
                vm.toString(-b.frontPending),
                " ",
                vm.toString(-a.frontPending)
            )
        );
    }

    function _tallyFill(string memory name, Filled memory f, FillTally memory t) internal pure {
        assertTrue(
            f.err != IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            string.concat(name, ": fillTick is not refused by the skipped liquidation")
        );
        if (f.ok) ++t.ran;
        else if (f.err == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector) ++t.nothingToDeliver;
        else ++t.refusedOtherwise;
    }

    function _fillWhileSkipped(Shape memory s, bool takesPendingOut, uint256 kind, uint256 amountIn, FillTally memory t)
        internal
        returns (Filled memory f_)
    {
        string memory name = _fillName(s, takesPendingOut, kind);
        uint256 snap = vm.snapshotState();
        PoolRead memory b = _readPool(pendingSide, pair.spotWad());
        f_ = _fillAs(takesPendingOut == pendingSide, takesPendingOut ? sellsPending[kind] : sellsOther[kind], amountIn);
        if (f_.ok) {
            PoolRead memory a = _readPool(pendingSide, b.spot);
            _assertNotDegraded(b, a, takesPendingOut);
            if (kind != 1) _assertTheFeeJoinsTheTokenBrought(f_, b, a, takesPendingOut);
            _check("after a fill while a liquidation is skipped");
            _logFill(name, f_, b, a, takesPendingOut);
            if (t.slot != 0) _recordFill(t, f_, b, a);
        } else {
            console2.log(string.concat("FILL-SKIPPED|", name, "|did not run"), uint256(uint32(f_.err)));
        }
        vm.revertToState(snap);
        _tallyFill(name, f_, t);
    }

    function _recordFill(FillTally memory t, Filled memory f, PoolRead memory b, PoolRead memory a) internal pure {
        uint256 slot = t.slot - 1;
        (t.brought[slot], t.taken[slot]) = (f.used, f.out);
        t.gain[slot] = slot < 3 ? a.reserveOther - b.reserveOther : a.reservePending - b.reservePending;
        t.fromPrepaid[slot] = a.frontPending > b.frontPending ? uint256(a.frontPending - b.frontPending) : 0;
        (t.skippedDebt, t.prepaid) = (b.dueDebt, b.frontPending < 0 ? uint256(-b.frontPending) : 0);
    }

    function _assertSwapOfTheSameWay(bool takesPendingOut) internal {
        bool isToken0Out = takesPendingOut == pendingSide;
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _swapTry(dave, isToken0Out, _reserve(!isToken0Out) / 2000);
        if (ok) _check("after the swap that brings the pending token back");
        vm.revertToState(snap);
        if (takesPendingOut) {
            assertFalse(ok, "the swap that takes the pending token out is refused");
            assertEq(err, IUniPoolPairCore.UniPoolPairLiquidationParked.selector, "refused by the skipped liquidation");
        } else {
            assertTrue(ok, "the swap that brings the pending token back stays open");
        }
    }

    function _nothingMoreToSettle() internal returns (bool settled_) {
        uint256 snap = vm.snapshotState();
        PoolRead memory b = _readPool(pendingSide, pair.spotWad());
        vm.prank(dave);
        pair.stabilize();
        PoolRead memory a = _readPool(pendingSide, b.spot);
        vm.revertToState(snap);
        settled_ = a.reservePending == b.reservePending && a.reserveOther == b.reserveOther
            && a.borrowedPending == b.borrowedPending;
    }

    function _fillTickWhileSkippedScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_stageSkipped(s, pendingSide)) return false;
        if (!_settleAllButTheSkipped(pendingSide)) {
            why = "nothing is left skipped once the rest is settled";
            return false;
        }
        if (!_nothingMoreToSettle()) {
            why = "the backlog is still draining";
            return false;
        }
        _check("skipped liquidation, the rest settled");
        FillTally memory t;
        for (uint256 way; way < 2; ++way) {
            uint256 whole = 1000 * _unit((way == 0) != pendingSide);
            for (uint256 kind; kind < 3; ++kind) {
                if (!(way == 0 ? pendingPlaced[kind] : otherPlaced[kind])) continue;
                t.slot = 3 * way + kind + 1;
                Filled memory f = _fillWhileSkipped(s, way == 0, kind, whole, t);
                t.slot = 0;
                if (f.ok) _fillWhileSkipped(s, way == 0, kind, f.used * fillShareBps / 10_000 + 1, t);
            }
            _assertSwapOfTheSameWay(way == 0);
        }
        lastFills = t;
        console2.log(
            string.concat("FILLS|", _shapeName(s), "|ran, nothing to deliver, refused otherwise"),
            t.ran,
            t.nothingToDeliver,
            t.refusedOtherwise
        );
        assertEq(t.refusedOtherwise, 0, "a fill that does not run has nothing to deliver, and nothing else stops it");
        exercised_ = t.ran != 0;
        if (!exercised_) why = "no fill ran";
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRepayLiquidationTest is HumanSpecRepayLiquidationScenarios {
    uint256 internal constant DRAWS = 48;

    function _fuzz(function(Shape memory) internal returns (bool) scenario, uint256 seed) internal {
        Shape memory s = _seededShape(seed);
        why = "";
        if (!scenario(s)) console2.log(string.concat("FUZZ-SKIPPED|", _shapeName(s), "|", why));
    }

    function test_partialRepay_returnsTheSameShareOfTheCollateral_tenCurves() public {
        assertGt(_census(_partialRepayScenario, "partial repay", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_partialRepay_returnsTheSameShareOfTheCollateral(uint256 seed) public {
        _fuzz(_partialRepayScenario, seed);
    }

    function test_repay_passesOverTheLimitAndUnderEveryOtherPause_tenCurves() public {
        assertGt(_census(_neverBlockedScenario, "repay never blocked", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_repay_passesOverTheLimitAndUnderEveryOtherPause(uint256 seed) public {
        _fuzz(_neverBlockedScenario, seed);
    }

    function test_main_aPausedRepayIsRefusedAndTheLoanIsStillLiquidated_tenCurves() public {
        assertGt(_census(_pauseThenLiquidationScenario, "paused repay", 0), 0, "no shape exercised the rule");
    }

    function test_repay_byAThirdPartyWithTheOwnersSignature_collateralGoesToTheOwner_tenCurves() public {
        assertGt(_census(_thirdPartyScenario, "third party repay", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_repay_byAThirdPartyWithTheOwnersSignature_collateralGoesToTheOwner(uint256 seed) public {
        _fuzz(_thirdPartyScenario, seed);
    }

    function test_close_inOneTransactionByTheRouter_equalsRepayThenSwapByHand_tenCurves() public {
        assertGt(_census(_routerCloseScenario, "router close", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_close_inOneTransactionByTheRouter_equalsRepayThenSwapByHand(uint256 seed) public {
        _fuzz(_routerCloseScenario, seed);
    }

    /// forge-config: default.isolate = true
    function test_liquidation_runsFirstInEveryActionThatTouchesThePool_tenCurves() public {
        assertGt(_census(_dueActionsScenario, "due actions", 2), 0, "no shape exercised the rule");
    }

    /// forge-config: default.isolate = true
    function testFuzz_liquidation_runsFirstInEveryActionThatTouchesThePool(uint256 seed) public {
        _fuzz(_dueActionsScenario, seed);
    }

    function test_liquidation_takesTheWholeCollateralForTheLps_fillsNoOrder_tenCurves() public {
        assertGt(_census(_liquidationOutcomeScenario, "liquidation outcome", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_liquidation_takesTheWholeCollateralForTheLps_fillsNoOrder(uint256 seed) public {
        _fuzz(_liquidationOutcomeScenario, seed);
    }

    function test_liquidation_longWaitsForTheBuyPrice_shortForTheSellPrice_tenCurves() public {
        assertGt(_census(_bandTriggerScenario, "band trigger", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_liquidation_longWaitsForTheBuyPrice_shortForTheSellPrice(uint256 seed) public {
        _fuzz(_bandTriggerScenario, seed);
    }

    function test_liquidation_everyDueLoanIsLiquidated_previewAndKeeperAgree_tenCurves() public {
        assertGt(_census(_allDueScenario, "all due", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_liquidation_everyDueLoanIsLiquidated_previewAndKeeperAgree(uint256 seed) public {
        _fuzz(_allDueScenario, seed);
    }

    /// forge-config: default.isolate = true
    function test_skippedLiquidation_whichActionsAreBlocked_tenCurves() public {
        assertGt(_census(_parkedActionsScenario, "skipped liquidation", 2), 0, "no shape exercised the rule");
    }

    /// forge-config: default.isolate = true
    function testFuzz_skippedLiquidation_whichActionsAreBlocked(uint256 seed) public {
        _fuzz(_parkedActionsScenario, seed);
    }

    function test_losses_lendersAreHeldThenLeaveWholeOnceTheMoneyIsBack_tenCurves() public {
        assertGt(_census(_lendersBlockedThenWholeScenario, "lenders held", 2), 0, "no shape exercised the rule");
    }

    function testFuzz_losses_lendersAreHeldThenLeaveWholeOnceTheMoneyIsBack(uint256 seed) public {
        _fuzz(_lendersBlockedThenWholeScenario, seed);
    }

    function test_losses_badDebtFallsOnTheLps_lendersLoseNothing_tenCurves() public {
        assertGt(_census(_badDebtScenario, "bad debt", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_losses_badDebtFallsOnTheLps_lendersLoseNothing(uint256 seed) public {
        _fuzz(_badDebtScenario, seed);
    }

    function test_lentCollateral_repayLeavesLikeAnUnlend_tokensOrSharesNeverBoth_tenCurves() public {
        assertGt(_census(_lentCollateralRepayScenario, "lent collateral repay", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_lentCollateral_repayLeavesLikeAnUnlend_tokensOrSharesNeverBoth(uint256 seed) public {
        _fuzz(_lentCollateralRepayScenario, seed);
    }

    function test_repay_pausedRepayIsRefused_otherActionsStayOpen_passesOnceThePauseIsLifted_tenCurves() public {
        assertGe(_census(_pausedRepayScenario, "paused repay, other actions open", 0), 8, "eight curves at least");
    }

    function test_repay_byAThirdParty_refusedWithoutTheOwnersSignature_paidAsTheOwnerWouldWithIt_tenCurves() public {
        assertGe(
            _census(_signatureOrNothingScenario, "third party repay needs the signature", 0), 9, "nine curves at least"
        );
    }

    function test_skippedLiquidation_moneyBringingActionsAreRefused_exceptTheSwapBackAndTheRepay_tenCurves() public {
        assertGe(_census(_moneyInWhileSkippedScenario, "money in while skipped", 0), 8, "eight curves at least");
    }

    function test_fillTick_whileALiquidationIsSkipped_staysOpenAndDoesNotDegradeThePool_tenCurves() public {
        assertGe(_census(_fillTickWhileSkippedScenario, "fills while skipped", 4), 12, "twelve shapes at least");
    }

    function test_fillTick_whileALiquidationOfTheOtherTokenIsSkipped_staysOpenAndDoesNotDegradeThePool_tenCurves()
        public
    {
        pendingSide = false;
        assertGe(
            _census(_fillTickWhileSkippedScenario, "fills while skipped, token1 pending", 4),
            12,
            "twelve shapes at least"
        );
    }

    function test_fillTick_whileALiquidationIsSkipped_theExample_whereTheFeeEnters_whatALentOrderTakes() public {
        assertTrue(_fillTickWhileSkippedScenario(_loopShape(0)), "the example runs");
        FillTally memory t = lastFills;
        assertEq(t.ran, 12, "the three kinds of orders are filled both ways, whole then in part");
        assertEq(t.skippedDebt / 1e16, 3_453_295, "34,532.95 of debt has its liquidation skipped");
        assertEq(t.prepaid / 1e16, 2_125_580, "21,255.80 of interest already paid is held for the lenders");
        uint16[6] memory brought = [2702, 2756, 3163, 10_774, 10_990, 11_211];
        uint16[6] memory taken = [5000, 5000, 5624, 5000, 5000, 5000];
        uint16[6] memory gain = [114, 117, 134, 457, 467, 476];
        for (uint256 slot; slot < 6; ++slot) {
            assertEq(t.brought[slot] / 1e16, brought[slot], "what the taker brings, in hundredths of a token");
            assertEq(t.taken[slot] / 1e16, taken[slot], "what the taker takes out, in hundredths of a token");
            assertEq(t.gain[slot] / 1e16, gain[slot], "what joins the LP reserve of the token brought");
            assertEq(
                t.fromPrepaid[slot] / 1e16, slot == 2 ? 624 : 0, "the yield a lent order of the pending token is paid"
            );
        }
    }

    function testFuzz_fillTick_whileALiquidationIsSkipped_staysOpenAndDoesNotDegradeThePool(uint256 seed) public {
        pendingSide = (seed >> 200) % 2 == 0;
        fillShareBps = bound(seed >> 208, 1, 9999);
        _fuzz(_fillTickWhileSkippedScenario, seed);
    }

    function _threeShapes(uint256 i) internal pure returns (Shape memory s_) {
        if (i == 0) return Shape({ tier: 10_000, curve: 0, fee: 0, decimals0: 18, decimals1: 18 });
        if (i == 1) return Shape({ tier: 3000, curve: 4, fee: 2, decimals0: 6, decimals1: 18 });
        s_ = Shape({ tier: 10_000, curve: 9, fee: 1, decimals0: 18, decimals1: 6 });
    }

    function _table(
        function(Shape memory) internal returns (bool) scenario,
        function(uint256) internal row,
        string memory name,
        uint256 rows,
        bool tenCurves
    ) internal {
        uint256 rowsExercised;
        uint256 shapes = tenCurves ? CURVES : 3;
        for (uint256 v; v < rows; ++v) {
            delete knobs;
            row(v);
            uint256 exercised;
            for (uint256 i; i < shapes; ++i) {
                Shape memory s = tenCurves ? _loopShape(i) : _threeShapes(i);
                why = "";
                uint256 snap = vm.snapshotState();
                bool ok = scenario(s);
                string memory reason = ok ? "" : string.concat("|", why);
                vm.revertToState(snap);
                console2.log(
                    string.concat(
                        ok ? "EXERCISED|" : "SKIPPED|", name, "|row ", vm.toString(v), "|", _shapeName(s), reason
                    )
                );
                if (ok) ++exercised;
            }
            console2.log(string.concat("ROW|", name, "|", vm.toString(v), "|", _knobsName()), exercised, shapes);
            if (exercised != 0) ++rowsExercised;
        }
        delete knobs;
        assertEq(rowsExercised, rows, string.concat(name, ": every row is exercised on at least one shape"));
    }

    function _draws(
        function(Shape memory) internal returns (bool) scenario,
        function(uint256) internal draw,
        string memory name
    ) internal {
        uint256 exercised;
        for (uint256 i; i < DRAWS; ++i) {
            uint256 seed = uint256(keccak256(abi.encode(name, i)));
            delete knobs;
            draw(seed);
            Shape memory s = _seededShape(seed >> 96);
            why = "";
            uint256 snap = vm.snapshotState();
            bool ok = scenario(s);
            string memory reason = ok ? "" : why;
            vm.revertToState(snap);
            if (ok) {
                ++exercised;
            } else {
                console2.log(string.concat("DRAW-SKIPPED|", name, "|", _shapeName(s), "|", reason, "|", _knobsName()));
            }
        }
        delete knobs;
        console2.log(string.concat("DRAWS|", name, "|exercised, drawn"), exercised, DRAWS);
        assertGt(exercised, 0, string.concat(name, ": no draw exercised the rule"));
    }

    function _fuzzed(
        function(Shape memory) internal returns (bool) scenario,
        function(uint256) internal draw,
        uint256 seed
    ) internal {
        delete knobs;
        draw(seed);
        Shape memory s = _seededShape(seed >> 96);
        why = "";
        if (!scenario(s)) console2.log(string.concat("FUZZ-SKIPPED|", _shapeName(s), "|", why, "|", _knobsName()));
        delete knobs;
    }

    function _ratios(uint8 when, uint16 borrowLimitBps, uint16 lendBorrowBps, uint32 lendFactorBps) internal {
        knobs.when = when;
        knobs.ratios = true;
        (knobs.borrowLimitBps, knobs.lendBorrowBps, knobs.lendFactorBps) =
        (borrowLimitBps, lendBorrowBps, lendFactorBps);
    }

    function _penalty(uint8 when, uint16 penaltyBps) internal {
        knobs.when = when;
        (knobs.penalty, knobs.penaltyBps) = (true, penaltyBps);
    }

    function _fees(uint24 lpFeePips, uint24 protocolFeePips) internal {
        knobs.fees = true;
        (knobs.lpFeePips, knobs.protocolFeePips, knobs.utilizationKinkBps) = (lpFeePips, protocolFeePips, 10_000);
    }

    function _rates(uint8 when, uint32 baseBps, uint32 optimalBps, uint32 addBps, uint24 protocolPips) internal {
        knobs.when = when;
        knobs.rates = true;
        (knobs.rateBaseBps, knobs.rateOptimalBps, knobs.rateAddBps) = (baseBps, optimalBps, addBps);
        (knobs.optimalPointBps, knobs.protocolInterestPips) = (9000, protocolPips);
    }

    function _band(uint8 when, uint64 priceDecay, uint16 toleranceBps, int16 tickBuffer) internal {
        knobs.when = when;
        knobs.band = true;
        (knobs.priceDecay, knobs.toleranceBps, knobs.tickBuffer) = (priceDecay, toleranceBps, tickBuffer);
    }

    function _penaltyRow(uint256 v) internal {
        if (v == 0) {
            _penalty(1, 1);
            _fees(1, 0);
        } else if (v == 1) {
            _penalty(1, 501);
        } else if (v == 3) {
            _penalty(1, 4000);
        } else if (v == 4) {
            _penalty(1, 4000);
            _fees(300_000, 99_999);
        } else if (v == 5) {
            _penalty(2, 4000);
        } else if (v == 6) {
            _penalty(2, 1);
            _fees(1, 0);
        } else if (v == 7) {
            knobs.when = 1;
            (knobs.loanFee, knobs.loanFeePips) = (true, FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS);
        }
    }

    function _feeRow(uint256 v) internal {
        if (v == 0) {
            knobs.when = 1;
            _fees(1, 0);
        } else if (v == 1) {
            _penalty(1, 4000);
            _fees(300_000, 99_999);
        } else if (v == 2) {
            knobs.when = 1;
            _fees(10_000, 7500);
            (knobs.outFeePips, knobs.feeGamma) = (140_000, 23e14);
        } else if (v == 3) {
            knobs.when = 1;
            _fees(42_500, 7500);
            knobs.utilizationMaxPips = 90_000;
        } else if (v == 4) {
            knobs.when = 1;
            _fees(42_500, 7500);
            (knobs.makerLentPips, knobs.makerPlainPips, knobs.lentBook) = (900_000, 100_000, true);
        } else if (v == 5) {
            knobs.when = 1;
            _fees(42_500, 7500);
            (knobs.makerLentPips, knobs.makerPlainPips) = (1_000_000, 1_000_000);
            (knobs.fill, knobs.fillMin, knobs.fillMax) = (true, 1, 1);
        } else if (v == 6) {
            _penalty(2, 4000);
            _fees(300_000, 99_999);
        } else if (v == 7) {
            knobs.when = 1;
            _fees(1, 149_998);
        } else {
            knobs.when = 1;
            (knobs.fill, knobs.fillMin, knobs.fillMax, knobs.lentBook) = (true, 0, 64, true);
        }
    }

    function _lentRow(uint256 v) internal {
        if (v == 0) _ratios(1, 50, 10_000, 1_000_000);
        else if (v == 1) _ratios(1, 300, 0, 100_000);
        else if (v == 2) _ratios(1, 8500, 9000, 10_000);
        else if (v == 3) _ratios(1, 200, 100, 100_000);
        else if (v == 4) _ratios(1, 100, 10_000, 100_000);
        else if (v == 5) _ratios(2, 8500, 9000, 10_000);
        else if (v == 6) _ratios(2, 0, 0, 0);
        else if (v == 7) _ratios(2, 100, 9000, 1);
        else if (v == 8) _ratios(2, 150, 0, 100_000);
        else if (v == 9) _ratios(2, 9999, 10_000, 1_000_000);
        else if (v == 10) _rates(1, 100_000, 0, 0, 900_000);
        else _rates(1, 0, 0, 0, 0);
        if (v >= 10) knobs.ratesOneSide = true;
    }

    function _lossRow(uint256 v) internal {
        if (v == 1) {
            _ratios(1, 8500, 10_000, 1_000_000);
            _penalty(1, 1);
            _fees(1, 0);
        } else if (v == 2) {
            _ratios(1, 0, 10_000, 1_000_000);
            _penalty(1, 501);
        } else if (v == 3) {
            _ratios(1, 9999, 5000, 30_000);
            _penalty(1, 4000);
        } else if (v == 4) {
            _ratios(1, 8500, 9000, 10_000);
            _penalty(1, 1500);
        } else if (v == 5) {
            _ratios(2, 100, 100, 10);
        }
    }

    function _deepRow(uint256 v) internal {
        if (v == 3) {
            _ratios(1, 9999, 5000, 1_000_000);
            _penalty(1, 4000);
        } else if (v == 5) {
            _ratios(2, 2000, 10_000, 1_000_000);
        } else if (v == 6) {
            _ratios(1, 500, 10_000, 1_000_000);
            _penalty(1, 1);
            _fees(1, 0);
            knobs.defaultPriceCaps = true;
        } else {
            _lossRow(v);
        }
    }

    function _lumpRow(uint256 v) internal {
        if (v == 1) {
            _ratios(1, 100, 10_000, 30_000);
            knobs.defaultPriceCaps = true;
        } else if (v == 2) {
            _ratios(1, 8500, 9000, 1_000_000);
        }
    }

    function _drawLump(uint256 seed) internal {
        _drawRatiosAtTheOpening(seed);
        knobs.defaultPriceCaps = ((seed >> 3) & 1) == 1;
    }

    function _repayRow(uint256 v) internal {
        if (v == 1) {
            _rates(1, 0, 0, 0, 0);
        } else if (v == 2) {
            _rates(1, 100_000, 0, 0, 900_000);
        } else if (v == 3) {
            _rates(1, 0, 1500, 18_500, 0);
        } else if (v == 4) {
            _rates(2, 100_000, 0, 0, 900_000);
        } else if (v == 5) {
            _penalty(2, 4000);
        } else if (v == 6) {
            _penalty(2, 1);
            _fees(1, 0);
        } else if (v == 7) {
            _ratios(2, 0, 0, 10_000);
        } else if (v == 8) {
            _ratios(1, 9999, 10_000, 1_000_000);
        }
    }

    function _bandRow(uint256 v) internal {
        if (v == 0) _band(1, 1, type(uint16).max, 4);
        else if (v == 1) _band(1, 3600, type(uint16).max, 4);
        else if (v == 2) _band(1, 120, type(uint16).max, 0);
        else if (v == 3) _band(1, 120, type(uint16).max, 60);
        else if (v == 4) _band(1, 120, 1000, 4);
        else if (v == 5) _band(1, 1, 100, 0);
        else if (v == 6) _band(1, 3600, 100, 0);
        else if (v == 7) _band(2, 1, type(uint16).max, 4);
        else _band(2, 3600, type(uint16).max, 200);
    }

    function _allDueRow(uint256 v) internal {
        if (v < 5) _bandRow(v == 4 ? 6 : v);
        else if (v == 5) _rates(1, 0, 1500, 18_500, 150_000);
        else if (v == 6) _rates(1, 1000, 0, 0, 0);
        else _rates(2, 100_000, 0, 0, 900_000);
    }

    function _parkedRow(uint256 v) internal {
        if (v == 0) _ratios(1, 500, 10_000, 1_000_000);
        else if (v == 1) _ratios(1, 9999, 5000, 30_000);
        else if (v == 2) _ratios(1, 8500, 2000, 1_000_000);
        else if (v == 3) _ratios(1, 8500, 9000, 10_000);
        else _ratios(1, 500, 10_000, 1_000_000);
        if (v == 4) knobs.defaultPriceCaps = true;
    }

    function _dueRow(uint256 v) internal {
        if (v == 0) {
            _penalty(1, 4000);
            _fees(300_000, 99_999);
        } else if (v == 1) {
            _ratios(1, 2000, 10_000, 1_000_000);
        } else {
            _band(1, 1, type(uint16).max, 4);
        }
    }

    function _drawRatios(uint256 seed) internal {
        seed = uint256(keccak256(abi.encode(seed, "ratios")));
        knobs.when = uint8(1 + (seed & 1));
        knobs.ratios = true;
        knobs.borrowLimitBps = uint16(bound(seed >> 8, 0, 9999));
        knobs.lendBorrowBps = uint16(bound(seed >> 40, 0, 10_000));
        knobs.lendFactorBps = (seed >> 72) % 3 == 0
            ? uint32(10 ** bound(seed >> 80, 0, 6))
            : uint32(bound(seed >> 80, 0, PairConstants.MAX_LEND_FACTOR_BPS));
    }

    function _drawRatiosAtTheOpening(uint256 seed) internal {
        _drawRatios(seed);
        knobs.when = 1;
    }

    function _drawPenaltyAndFees(uint256 seed) internal {
        seed = uint256(keccak256(abi.encode(seed, "penalty")));
        knobs.when = uint8(1 + (seed & 1));
        (knobs.penalty, knobs.fees) = (true, true);
        uint256 penalty = bound(seed >> 8, 1, FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS);
        uint256 worst = bound(seed >> 40, 1, penalty * 100 - 1);
        uint256 protocol = bound(seed >> 72, 0, worst - 1);
        uint256 mode = (seed >> 104) % 4;
        uint256 utilization = mode >= 2 ? bound(seed >> 112, 0, worst - protocol - 1) : 0;
        uint256 top = worst - protocol - utilization;
        knobs.penaltyBps = uint16(penalty);
        knobs.protocolFeePips = uint24(protocol);
        knobs.utilizationMaxPips = uint24(utilization);
        knobs.utilizationKinkBps = uint16(bound(seed >> 144, 10_000, type(uint16).max));
        if (mode % 2 == 1) {
            knobs.outFeePips = uint24(top);
            knobs.lpFeePips = uint24(bound(seed >> 176, 1, top));
            knobs.feeGamma = uint64(bound(seed >> 208, 1, 1e18));
        } else {
            knobs.lpFeePips = uint24(top);
        }
        knobs.makerLentPips = uint24(bound(seed >> 216, 0, 1_000_000));
        knobs.makerPlainPips = uint24(bound(seed >> 232, 0, 1_000_000));
        knobs.lentBook = ((seed >> 4) & 1) == 1;
    }

    function _drawRates(uint256 seed) internal {
        seed = uint256(keccak256(abi.encode(seed, "rates")));
        knobs.when = uint8(1 + (seed & 1));
        knobs.rates = true;
        uint256 sum = bound(seed >> 8, 0, FactoryConstants.MAX_INTEREST_RATE_BPS);
        uint256 base = bound(seed >> 40, 0, sum);
        uint256 optimal = bound(seed >> 72, 0, sum - base);
        knobs.rateBaseBps = uint32(base);
        knobs.rateOptimalBps = uint32(optimal);
        knobs.rateAddBps = uint32(sum - base - optimal);
        knobs.optimalPointBps = uint16(bound(seed >> 104, 1, 9999));
        knobs.protocolInterestPips = uint24(bound(seed >> 136, 0, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS));
    }

    function _drawBand(uint256 seed) internal {
        seed = uint256(keccak256(abi.encode(seed, "band")));
        knobs.when = uint8(1 + (seed & 1));
        knobs.band = true;
        knobs.priceDecay = uint64(bound(seed >> 8, 1, FactoryConstants.MAX_PRICE_DECAY));
        uint256 guard = (seed >> 40) % 3;
        knobs.toleranceBps = guard == 0
            ? type(uint16).max
            : uint16(bound(seed >> 48, FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, guard == 1 ? 2000 : 65_534));
        knobs.tickBuffer = int16(int256(bound(seed >> 80, 0, ((seed >> 44) & 1) == 0 ? 60 : 32_767)));
    }

    function _drawLoss(uint256 seed) internal {
        _drawRatios(seed);
        _drawPenaltyAndFees(seed);
        knobs.lentBook = false;
    }

    function _drawRepay(uint256 seed) internal {
        _drawRatios(seed);
        _drawPenaltyAndFees(seed);
        _drawRates(seed);
    }

    function _drawBandAndRates(uint256 seed) internal {
        _drawRates(seed);
        _drawBand(seed);
    }

    function _drawEverything(uint256 seed) internal {
        _drawRatios(seed);
        _drawPenaltyAndFees(seed);
        _drawRates(seed);
        _drawBand(seed);
        knobs.fill = true;
        knobs.fillMax = uint16(bound(seed >> 16, 1, PairConstants.HARD_MAX_FILL_TICKS));
        knobs.fillMin = uint16(bound(seed >> 32, 0, knobs.fillMax));
    }

    function test_penalty_theSurplusIsThePenaltyAtEveryValue_andGoesToTheLps_tenCurves() public {
        _table(_penaltyScenario, _penaltyRow, "penalty", 8, true);
    }

    function testFuzz_penalty_theSurplusIsThePenaltyAtEveryValue(uint256 seed) public {
        _fuzzed(_penaltyScenario, _drawPenaltyAndFees, seed);
    }

    function test_penalty_theSurplusIsThePenalty_fortyEightDraws() public {
        _draws(_penaltyScenario, _drawPenaltyAndFees, "penalty draws");
    }

    function test_liquidation_takesAllFillsNoOrderPaysNoFee_atEveryFeeSetting_tenCurves() public {
        _table(_liquidationOutcomeScenario, _feeRow, "liquidation outcome under fees", 9, true);
    }

    function testFuzz_liquidation_takesAllFillsNoOrderPaysNoFee_atEveryFeeSetting(uint256 seed) public {
        _fuzzed(_liquidationOutcomeScenario, _drawPenaltyAndFees, seed);
    }

    function test_liquidation_takesAllFillsNoOrderPaysNoFee_fortyEightDraws() public {
        _draws(_liquidationOutcomeScenario, _drawPenaltyAndFees, "liquidation outcome draws");
    }

    function test_close_byTheRouterIsAPlainSwap_atEveryFeeSetting_tenCurves() public {
        _table(_routerCloseScenario, _feeRow, "router close under fees", 9, true);
    }

    function testFuzz_close_byTheRouterIsAPlainSwap_atEveryFeeSetting(uint256 seed) public {
        _fuzzed(_routerCloseScenario, _drawPenaltyAndFees, seed);
    }

    function test_close_byTheRouterIsAPlainSwap_fortyEightDraws() public {
        _draws(_routerCloseScenario, _drawPenaltyAndFees, "router close draws");
    }

    function test_lentCollateral_repayLeavesLikeAnUnlend_atEveryRatio_tenCurves() public {
        _table(_lentCollateralRepayScenario, _lentRow, "lent collateral ratios", 12, true);
    }

    function testFuzz_lentCollateral_repayLeavesLikeAnUnlend_atEveryRatio(uint256 seed) public {
        _fuzzed(_lentCollateralRepayScenario, _drawRatios, seed);
    }

    function test_lentCollateral_repayLeavesLikeAnUnlend_fortyEightDraws() public {
        _draws(_lentCollateralRepayScenario, _drawRatios, "lent collateral draws");
    }

    function test_losses_badDebtFallsOnTheLps_atEveryRatioAndPenalty_tenCurves() public {
        _table(_badDebtScenario, _lossRow, "bad debt settings", 6, true);
    }

    function testFuzz_losses_badDebtFallsOnTheLps_atEveryRatioAndPenalty(uint256 seed) public {
        _fuzzed(_badDebtScenario, _drawLoss, seed);
    }

    function test_losses_badDebtFallsOnTheLps_fortyEightDraws() public {
        _draws(_badDebtScenario, _drawLoss, "bad debt draws");
    }

    function test_losses_pastTheLpReserveTheLendersKeepEverything_atEveryRatioAndPenalty_tenCurves() public {
        _table(_deepBadDebtScenario, _deepRow, "deep bad debt settings", 7, true);
    }

    function test_losses_aPriceBiggerThanTheLpReserveIsCarriedByNobody_lendersKeepEverything_tenCurves() public {
        _table(_oversizedPriceScenario, _lumpRow, "one price past the LP reserve", 3, true);
    }

    function testFuzz_losses_aPriceBiggerThanTheLpReserve_lendersKeepEverything(uint256 seed) public {
        _fuzzed(_oversizedPriceScenario, _drawLump, seed);
    }

    function test_losses_aPriceBiggerThanTheLpReserve_fortyEightDraws() public {
        _draws(_oversizedPriceScenario, _drawLump, "one price draws");
    }

    function testFuzz_losses_pastTheLpReserveTheLendersKeepEverything(uint256 seed) public {
        _fuzzed(_deepBadDebtScenario, _drawLoss, seed);
    }

    function test_losses_pastTheLpReserveTheLendersKeepEverything_fortyEightDraws() public {
        _draws(_deepBadDebtScenario, _drawLoss, "deep bad debt draws");
    }

    function test_losses_lendersHeldThenWhole_atEveryRatio_tenCurves() public {
        _table(_lendersBlockedThenWholeScenario, _parkedRow, "lenders held settings", 5, true);
    }

    function testFuzz_losses_lendersHeldThenWhole_atEveryRatio(uint256 seed) public {
        _fuzzed(_lendersBlockedThenWholeScenario, _drawRatiosAtTheOpening, seed);
    }

    function test_losses_lendersHeldThenWhole_fortyEightDraws() public {
        _draws(_lendersBlockedThenWholeScenario, _drawRatiosAtTheOpening, "lenders held draws");
    }

    function test_partialRepay_sameShareAtEveryRateAndSetting_tenCurves() public {
        _table(_partialRepayScenario, _repayRow, "partial repay settings", 9, true);
    }

    function testFuzz_partialRepay_sameShareAtEveryRateAndSetting(uint256 seed) public {
        _fuzzed(_partialRepayScenario, _drawRepay, seed);
    }

    function test_partialRepay_sameShareAtEveryRateAndSetting_fortyEightDraws() public {
        _draws(_partialRepayScenario, _drawRepay, "partial repay draws");
    }

    function test_partialRepay_passesExactlyWhenTheRestIsAtLeastTheMinimumLoan_tenCurves() public {
        assertGt(_census(_minimumScenario, "minimum loan size", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_partialRepay_passesExactlyWhenTheRestIsAtLeastTheMinimumLoan(uint256 seed) public {
        minimumSeed = seed | 1;
        Shape memory s = _seededShape(seed >> 96);
        why = "";
        if (!_minimumScenario(s)) console2.log(string.concat("FUZZ-SKIPPED|", _shapeName(s), "|", why));
    }

    function test_repay_passesAtBothBoundsOfEverySetting_plainCollateralInTokens_tenCurves() public {
        assertGt(_census(_everySettingScenario, "every setting", 4), 0, "no shape exercised the rule");
    }

    function testFuzz_repay_passesWithEverySettingDrawnAtOnce(uint256 seed) public {
        _fuzzed(_everySettingAtOnceScenario, _drawEverything, seed);
    }

    function test_repay_passesWithEverySettingDrawnAtOnce_fortyEightDraws() public {
        _draws(_everySettingAtOnceScenario, _drawEverything, "every setting draws");
    }

    function test_repay_byAThirdPartyAtEverySetting_threeCurves() public {
        _table(_thirdPartyScenario, _repayRow, "third party repay settings", 9, false);
    }

    function test_liquidation_longOnTheBuyPriceShortOnTheSellPrice_atEveryBandSetting_tenCurves() public {
        _table(_bandTriggerScenario, _bandRow, "band settings", 9, true);
    }

    function testFuzz_liquidation_longOnTheBuyPriceShortOnTheSellPrice_atEveryBandSetting(uint256 seed) public {
        _fuzzed(_bandTriggerScenario, _drawBand, seed);
    }

    function test_liquidation_longOnTheBuyPriceShortOnTheSellPrice_fortyEightDraws() public {
        _draws(_bandTriggerScenario, _drawBand, "band draws");
    }

    function test_liquidation_everyDueLoanIsLiquidated_atEveryBandSettingAndRate_tenCurves() public {
        _table(_allDueScenario, _allDueRow, "all due settings", 8, true);
    }

    function testFuzz_liquidation_everyDueLoanIsLiquidated_atEveryBandSettingAndRate(uint256 seed) public {
        _fuzzed(_allDueScenario, _drawBandAndRates, seed);
    }

    function test_liquidation_everyDueLoanIsLiquidated_fortyEightDraws() public {
        _draws(_allDueScenario, _drawBandAndRates, "all due draws");
    }

    /// forge-config: default.isolate = true
    function test_skippedLiquidation_sameActionsBlockedAtEveryRatio_threeCurves() public {
        _table(_parkedActionsScenario, _parkedRow, "skipped liquidation settings", 5, false);
    }

    /// forge-config: default.isolate = true
    function testFuzz_skippedLiquidation_sameActionsBlockedAtEveryRatio(uint256 seed) public {
        _fuzzed(_parkedActionsScenario, _drawRatiosAtTheOpening, seed);
    }

    /// forge-config: default.isolate = true
    function test_skippedLiquidation_sameActionsBlocked_fortyEightDraws() public {
        _draws(_parkedActionsScenario, _drawRatiosAtTheOpening, "skipped liquidation draws");
    }

    /// forge-config: default.isolate = true
    function test_liquidation_runsFirstInEveryAction_atOtherSettings_threeCurves() public {
        _table(_dueActionsScenario, _dueRow, "due actions settings", 3, false);
    }

    function _fillRow(uint256 v) internal {
        knobs.when = 1;
        if (v == 0) {
            _fees(1, 0);
        } else if (v == 1) {
            _fees(10_000, 7500);
            (knobs.outFeePips, knobs.feeGamma) = (140_000, 23e14);
        } else if (v == 2) {
            _fees(42_500, 7500);
            knobs.utilizationMaxPips = 90_000;
        } else if (v == 3) {
            _fees(42_500, 7500);
            (knobs.makerLentPips, knobs.makerPlainPips) = (900_000, 100_000);
        } else if (v == 4) {
            _fees(42_500, 7500);
            (knobs.makerLentPips, knobs.makerPlainPips) = (1_000_000, 1_000_000);
        } else if (v == 5) {
            _fees(1, 149_998);
        } else if (v == 6) {
            _ratios(1, 500, 10_000, 1_000_000);
        } else {
            _ratios(1, 9999, 5000, 30_000);
        }
    }

    function _drawFill(uint256 seed) internal {
        _drawRatiosAtTheOpening(seed);
        _drawPenaltyAndFees(seed);
    }

    function test_fillTick_whileALiquidationIsSkipped_atEveryFeeSettingAndRatio_tenCurves() public {
        _table(_fillTickWhileSkippedScenario, _fillRow, "fills while skipped, settings", 8, true);
    }

    function test_fillTick_whileALiquidationOfTheOtherTokenIsSkipped_atEveryFeeSettingAndRatio_tenCurves() public {
        pendingSide = false;
        _table(_fillTickWhileSkippedScenario, _fillRow, "fills while skipped, token1 pending, settings", 8, true);
    }

    function testFuzz_fillTick_whileALiquidationIsSkipped_atEveryFeeSettingAndRatio(uint256 seed) public {
        pendingSide = (seed >> 200) % 2 == 0;
        fillShareBps = bound(seed >> 208, 1, 9999);
        _fuzzed(_fillTickWhileSkippedScenario, _drawFill, seed);
    }
}

contract HumanSpecRepayLiquidationHandler {
    HumanSpecRepayLiquidationInvariantBase internal immutable suite;

    constructor(HumanSpecRepayLiquidationInvariantBase suite_) {
        suite = suite_;
    }

    function borrow(uint256 seed) external {
        _run(abi.encodeCall(suite.actBorrow, (seed)));
    }

    function repay(uint256 seed) external {
        _run(abi.encodeCall(suite.actRepay, (seed)));
    }

    function swap(uint256 seed) external {
        _run(abi.encodeCall(suite.actSwap, (seed)));
    }

    function wait(uint256 seed) external {
        _run(abi.encodeCall(suite.actWait, (seed)));
    }

    function lend(uint256 seed) external {
        _run(abi.encodeCall(suite.actLend, (seed)));
    }

    function liquidate(uint256 seed) external {
        _run(abi.encodeCall(suite.actLiquidate, (seed)));
    }

    function setting(uint256 seed) external {
        _run(abi.encodeCall(suite.actSetting, (seed)));
    }

    function _run(bytes memory data) internal {
        (bool ok, bytes memory err) = address(suite).call(data);
        if (!ok && err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract HumanSpecRepayLiquidationInvariantBase is HumanSpecRepayLiquidationFixture {
    HumanSpecRepayLiquidationHandler internal handler;
    uint256 public repayRefused;
    bytes4 public lastRefusal;
    uint256 public plainNotInTokens;
    uint256 public indexDrops;
    uint256 public repays;
    uint256 public foundLiquidated;
    uint256 public settingsChanged;
    uint256 internal lastIndex0;
    uint256 internal lastIndex1;

    function _shape() internal pure virtual returns (Shape memory s_);

    function setUp() public override {
        super.setUp();
        _openSeasoned(_shape());
        _setLendFactor(true, 30_000);
        _setLendFactor(false, 30_000);
        _lend(theLender, true, _reserve(true) / 50);
        _lend(theLender, false, _reserve(false) / 50);
        (lastIndex0, lastIndex1) = (_index(true), _index(false));
        handler = new HumanSpecRepayLiquidationHandler(this);
        targetContract(address(handler));
    }

    function _after() internal {
        uint256 i0 = _index(true);
        uint256 i1 = _index(false);
        if (i0 < lastIndex0 || i1 < lastIndex1) ++indexDrops;
        (lastIndex0, lastIndex1) = (i0, i1);
    }

    function actBorrow(uint256 seed) external {
        bool side = seed % 2 == 0;
        uint256 amount = bound(seed >> 8, _reserve(side) / 2000, _reserve(side) / 200);
        (bool ok, LoanId id) = _borrowNear(theBorrower, side, amount, int24(int256(1 + (seed >> 40) % 6)));
        if (ok && (seed >> 48) % 3 == 0) _toggleCollateral(theBorrower, id, true);
        _after();
    }

    function actRepay(uint256 seed) external {
        if (theBorrowerLoans.length == 0) return;
        LoanId id = theBorrowerLoans[seed % theBorrowerLoans.length];
        LoanInfo memory loan = _p().getLoan(id);
        if (loan.owner != theBorrower || !_active(id)) return;
        bool whole = (seed >> 16) % 2 == 0 || loan.amount / 2 < 2 * _minAmount(loan.isToken0);
        MockERC20Flex collateral = loan.isToken0 ? token1 : token0;
        uint256 before = collateral.balanceOf(theBorrower);
        uint256 sharesBefore = _supplyShares(theBorrower, !loan.isToken0);
        (bool ok, bool success,, bytes4 err) =
            _repayTry(theBorrower, id, whole ? loan.amount : loan.amount / 2, address(0), false);
        if (!ok) {
            ++repayRefused;
            lastRefusal = err;
        } else if (!success) {
            ++foundLiquidated;
        } else {
            ++repays;
            uint256 released = loan.collateral - _p().getLoan(id).collateral;
            bool inTokens = collateral.balanceOf(theBorrower) - before == released
                && _supplyShares(theBorrower, !loan.isToken0) == sharesBefore;
            if (!loan.isLent && !inTokens) ++plainNotInTokens;
        }
        _after();
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        uint256 reserveIn = _reserveIn(isToken0Out);
        _otherSwap(uint128(bound(seed >> 8, reserveIn / 5000, reserveIn / 8)), isToken0Out);
        _after();
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 3 days));
        pair.updateState();
        _after();
    }

    function actLend(uint256 seed) external {
        bool side = seed % 2 == 0;
        if ((seed >> 8) % 2 == 0) {
            _lend(theLender, side, bound(seed >> 16, _reserve(side) / 1000, _reserve(side) / 20));
        } else {
            uint256 most = _p().getMaxUnlendAssets(theLender, side);
            if (most != 0) _unlendAssets(theLender, side, bound(seed >> 16, 1, most));
        }
        _after();
    }

    function actLiquidate(uint256) external {
        _liquidate();
        _after();
    }

    function actSetting(uint256 seed) external {
        delete knobs;
        uint256 kind = seed % 4;
        if (kind == 0) {
            knobs.ratios = true;
            knobs.borrowLimitBps = uint16(bound(seed >> 8, 0, 9999));
            knobs.lendBorrowBps = uint16(bound(seed >> 40, 0, 10_000));
            knobs.lendFactorBps = uint32(bound(seed >> 72, 0, PairConstants.MAX_LEND_FACTOR_BPS));
        } else if (kind == 1) {
            knobs.rates = true;
            uint256 sum = bound(seed >> 8, 0, FactoryConstants.MAX_INTEREST_RATE_BPS);
            knobs.rateBaseBps = uint32(bound(seed >> 40, 0, sum));
            knobs.rateAddBps = uint32(sum - knobs.rateBaseBps);
            knobs.optimalPointBps = uint16(bound(seed >> 72, 1, 9999));
            knobs.protocolInterestPips = uint24(bound(seed >> 104, 0, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS));
        } else if (kind == 2) {
            (knobs.penalty, knobs.fees) = (true, true);
            uint256 penalty = bound(seed >> 8, 1, FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS);
            uint256 worst = bound(seed >> 40, 1, penalty * 100 - 1);
            knobs.penaltyBps = uint16(penalty);
            knobs.protocolFeePips = uint24(bound(seed >> 72, 0, worst - 1));
            knobs.lpFeePips = uint24(worst - knobs.protocolFeePips);
            knobs.utilizationKinkBps = 10_000;
        } else {
            knobs.band = true;
            knobs.priceDecay = uint64(bound(seed >> 8, 1, FactoryConstants.MAX_PRICE_DECAY));
            knobs.toleranceBps = type(uint16).max;
            knobs.tickBuffer = int16(int256(bound(seed >> 40, 0, 60)));
        }
        _applyKnobs();
        delete knobs;
        ++settingsChanged;
        _after();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_aRepayOfALiveLoanIsNeverRefused() public view {
        assertEq(repayRefused, 0, "a repay is never blocked, whatever the state of the pool");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_aPlainCollateralAlwaysComesBackInTokens() public view {
        assertEq(plainNotInTokens, 0, "a collateral that is not lent always comes back in tokens");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_theLendersIndexNeverGoesDown() public view {
        assertEq(indexDrops, 0, "no loss is ever written on what is lent");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_neverShortOfBacking() public {
        _check("invariant");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRepayLiquidationInvariantFlattestCurveModel is HumanSpecRepayLiquidationInvariantBase {
    function _shape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: 0, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRepayLiquidationInvariantDefaultCurveModel is HumanSpecRepayLiquidationInvariantBase {
    function _shape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: 2, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRepayLiquidationInvariantSteepestCurveModel is HumanSpecRepayLiquidationInvariantBase {
    function _shape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: 1, decimals0: 18, decimals1: 6 });
    }
}
