// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm, VmSafe } from "forge-std/Vm.sol";

import {
    BorrowParams,
    FeeParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairBorrowMultipleFixture } from "./UniPoolPairBorrowMultipleFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

abstract contract UniPoolPairBorrowMultipleEquivalenceFuzz is UniPoolPairBorrowMultipleFixture, BackingSurplusOracle {
    struct FloorTerms {
        CryptoSwapMath.CurveState curve;
        CryptoSwapMath.CurveState basis;
        bool isToken0Out;
        uint128 amountOut;
        FeeParams fees;
        bool priced;
        uint128 amountIn;
    }

    function testFuzz_borrowMultiple_matchesSequentialSingleLoans(
        uint256 seed,
        uint8 nRaw,
        uint24 feeRaw,
        uint128 lendRaw,
        bool defaultCaps,
        uint16 daysRaw,
        bool isToken0,
        bool sameTick
    ) public {
        Knobs memory k = Knobs({
            isToken0: isToken0,
            n: _bound(nRaw, 1, 8),
            feePips: uint24(_bound(feeRaw, 0, 100_000)),
            lend: lendRaw % 3 == 0 ? 0 : uint128(_bound(lendRaw, 1e18, isToken0 ? 1_400_000e18 : 700_000e18)),
            defaultCaps: defaultCaps,
            warpDays: _bound(daysRaw, 0, 400),
            sameTick: sameTick,
            seed: seed
        });
        (Book memory s, Book memory m, uint256 start, LoanParams[] memory lps) = _run(k);
        assertEq(m.ok, s.ok, "the batch and the sequence disagree on acceptance");
        if (m.ok) {
            _assertSameBook(s, m);
            _assertEachLoanCoversItsOwnSwapWhereItBooks(start, k.isToken0, lps, m.infos);
        } else {
            assertEq(m.err, s.err, "the batch and the sequence refuse on different errors");
        }
    }

    function testFuzz_borrowMultiple_slippageBoundMatchesSequentialSingleLoans(
        uint256 seed,
        uint8 nRaw,
        uint24 feeRaw,
        bool isToken0,
        uint8 tightMask,
        uint8 slackRaw
    ) public {
        Knobs memory k = Knobs({
            isToken0: isToken0,
            n: _bound(nRaw, 1, 6),
            feePips: uint24(_bound(feeRaw, 100, 100_000)),
            lend: 0,
            defaultCaps: false,
            warpDays: 0,
            sameTick: false,
            seed: seed
        });
        _fundAlice();
        _prepare(k);
        LoanParams[] memory lps = _loans(k);
        (uint128[] memory c, uint256[] memory f) = _perLoanTerms(k.isToken0, lps);
        int256 slack = int256(uint256(slackRaw % 5)) - 2;
        for (uint256 i; i < lps.length; ++i) {
            if (c[i] == 0 || (tightMask >> (i % 8)) & 1 == 0) continue;
            int256 limit = int256(uint256(c[i]) + f[i]) + slack;
            lps[i].maxCollateralIn = limit <= 0 ? 0 : uint128(uint256(limit));
        }
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(k.isToken0, lps);
        vm.revertToState(snap);
        Book memory m = _multi(k.isToken0, lps);
        assertEq(m.ok, s.ok, "slippage: the batch and the sequence disagree on acceptance");
        if (m.ok) _assertSameLoans(s, m);
        else assertEq(m.err, s.err, "slippage: the batch and the sequence refuse on different errors");
    }

    function testFuzz_borrowMultiple_utilizationSurchargeMatchesSequentialSingleLoans(
        uint256 seed,
        uint8 nRaw,
        uint24 maxRaw,
        uint16 kinkRaw,
        uint128 lendRaw,
        bool isToken0
    ) public {
        factory.setUtilizationFee(uint24(_bound(maxRaw, 100, 99_900)), uint16(_bound(kinkRaw, 10_000, 11_000)), _only());
        Knobs memory k = Knobs({
            isToken0: isToken0,
            n: _bound(nRaw, 1, 8),
            feePips: 100,
            lend: lendRaw % 2 == 0 ? 0 : uint128(_bound(lendRaw, 1e18, isToken0 ? 1_400_000e18 : 700_000e18)),
            defaultCaps: false,
            warpDays: 0,
            sameTick: false,
            seed: seed
        });
        (Book memory s, Book memory m,,) = _run(k);
        assertEq(m.ok, s.ok, "surcharge: the batch and the sequence disagree on acceptance");
        if (m.ok) _assertSameBook(s, m);
        else assertEq(m.err, s.err, "surcharge: the batch and the sequence refuse on different errors");
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _assertPoolNotShort() internal {
        _check("borrow batch");
    }

    function _loansOfOneAmount(Knobs memory k, uint8 failRaw) internal view returns (LoanParams[] memory lps_) {
        lps_ = new LoanParams[](k.n);
        int24 base = _entryTick(k.isToken0);
        uint256 room = type(uint256).max;
        for (uint256 i; i < k.n; ++i) {
            int24 tick = base + (k.sameTick ? int24(2) : int24(int256(2 + i)));
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, k.isToken0);
            room = _min(room, _min(onTick, inRange));
            lps_[i] = LoanParams({ amountOut: 0, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        }
        (uint128 min0, uint128 min1) = _v().getMinTokenAmounts();
        uint256 lo = k.isToken0 ? min0 : min1;
        uint256 hi = room / k.n;
        uint128 amount = uint128(_bound(uint256(keccak256(abi.encode(k.seed))), lo, hi > lo ? hi : lo));
        for (uint256 i; i < k.n; ++i) {
            lps_[i].amountOut = amount;
        }
        uint256 at = failRaw % k.n;
        uint256 kind = (failRaw >> 4) % 4;
        if (kind == 1) lps_[at].liquidationTick = base - 3;
        else if (kind == 2) lps_[at].maxCollateralIn = 1;
        else if (kind == 3) lps_[at].amountOut = type(uint128).max >> 8;
    }

    function testFuzz_borrowMultiple_loansOfOneAmountMatchSequentialSingleLoans(
        uint256 seed,
        uint8 nRaw,
        bool isToken0,
        bool sameTick,
        bool surcharge,
        uint8 failRaw
    ) public {
        if (surcharge) factory.setUtilizationFee(90_000, 10_000, _only());
        Knobs memory k = Knobs({
            isToken0: isToken0,
            n: _bound(nRaw, 2, 16),
            feePips: 100,
            lend: 0,
            defaultCaps: false,
            warpDays: 0,
            sameTick: sameTick,
            seed: seed
        });
        _fundAlice();
        _prepare(k);
        LoanParams[] memory lps = _loansOfOneAmount(k, failRaw);
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(k.isToken0, lps);
        vm.revertToState(snap);
        Book memory m = _multi(k.isToken0, lps);
        assertEq(m.ok, s.ok, "one amount: the batch and the sequence disagree on acceptance");
        if (m.ok) _assertSameBook(s, m);
        else assertEq(m.err, s.err, "one amount: the batch and the sequence refuse on different errors");
        _assertPoolNotShort();
    }

    function _sideRoom(bool isToken0, int24 tick) internal returns (uint256 room_) {
        (uint256 r0, uint256 r1) = _v().getReserves();
        uint256 hi = (isToken0 ? r0 : r1) * 2;
        while (hi - room_ > 1) {
            uint256 mid = (room_ + hi) / 2;
            uint256 snap = vm.snapshotState();
            vm.prank(alice);
            try pair.borrow(
                BorrowParams({
                    isToken0: isToken0,
                    loanParams: LoanParams({
                        amountOut: uint128(mid), liquidationTick: tick, maxCollateralIn: type(uint128).max
                    }),
                    owner: alice,
                    to: alice,
                    callbackData: ""
                })
            ) returns (
                LoanId, uint128, bytes memory lbBatch1
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                room_ = mid;
            } catch (bytes memory err) {
                if (bytes4(err) == IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector) hi = mid;
                else room_ = mid;
            }
            vm.revertToState(snap);
        }
    }

    function testFuzz_borrowMultiple_atTheSideCapMatchesSequentialSingleLoans(uint8 nRaw, bool isToken0, bool past)
        public
    {
        factory.setBorrowLimitBps(500, _only());
        _fundAlice();
        pair.updateState();
        uint256 n = _bound(nRaw, 1, 16);
        int24 first = _entryTick(isToken0) + 30;
        uint256 room = _sideRoom(isToken0, first);
        LoanParams[] memory lps = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            lps[i] = LoanParams({
                amountOut: uint128(room / n),
                liquidationTick: first + int24(int256(i)),
                maxCollateralIn: type(uint128).max
            });
        }
        lps[n - 1].amountOut += uint128(room % n) + (past ? 1 : 0);
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(isToken0, lps);
        vm.revertToState(snap);
        Book memory m = _multi(isToken0, lps);
        assertEq(m.ok, s.ok, "at the cap: the batch and the sequence disagree on acceptance");
        if (m.ok) _assertSameBook(s, m);
        else assertEq(m.err, s.err, "at the cap: the batch and the sequence refuse on different errors");
        if (past) assertFalse(m.ok, "one wei past the side cap is refused");
        _assertPoolNotShort();
    }

    function _modelQueries(Vm.AccountAccess[] memory accesses) internal view returns (bytes[] memory queries_) {
        address model = address(_v().getCapacityModel());
        uint256 n;
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].account == model && accesses[i].kind == VmSafe.AccountAccessKind.StaticCall) ++n;
        }
        queries_ = new bytes[](n);
        n = 0;
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].account == model && accesses[i].kind == VmSafe.AccountAccessKind.StaticCall) {
                queries_[n++] = accesses[i].data;
            }
        }
    }

    function _seasonSide(bool isToken0, uint256 warpDays) internal {
        _seasonSideAt(isToken0, warpDays, 50);
    }

    function _seasonSideAt(bool isToken0, uint256 warpDays, int24 offset) internal {
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 500,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            _side(isToken0)
        );
        pair.updateState();
        int24 tick = _entryTick(isToken0) + offset;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, isToken0);
        vm.prank(alice);
        pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: uint128(_min(onTick, inRange) / 7),
                    liquidationTick: tick,
                    maxCollateralIn: type(uint128).max
                }),
                owner: alice,
                to: alice,
                callbackData: ""
            })
        );
        vm.warp(vm.getBlockTimestamp() + warpDays * 1 days + 4321);
        pair.updateState();
    }

    function _assertEachLoanQueriesTheModelAsASingleLoanWould(Knobs memory k, uint256 warpDays, bool oneAmount)
        internal
    {
        _fundAlice();
        _prepare(k);
        _seasonSide(k.isToken0, warpDays);
        assertNotEq(
            k.isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1(), RAY, "the multiplier moved"
        );
        LoanParams[] memory lps = oneAmount ? _loansOfOneAmount(k, 0) : _loans(k);
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        Book memory s = _singles(k.isToken0, lps);
        bytes[] memory single = _modelQueries(vm.stopAndReturnStateDiff());
        vm.revertToState(snap);
        vm.startStateDiffRecording();
        Book memory m = _multi(k.isToken0, lps);
        bytes[] memory batch = _modelQueries(vm.stopAndReturnStateDiff());
        assertEq(m.ok, s.ok, "queries: the batch and the sequence disagree on acceptance");
        if (oneAmount) assertTrue(m.ok, "loans of one amount within the room are all booked");
        if (m.ok) assertGe(batch.length, lps.length, "every loan of the batch queried the model");
        assertEq(batch.length, single.length, "the batch and the sequence query the model a different number of times");
        for (uint256 i; i < batch.length; ++i) {
            assertEq(
                batch[i], single[i], "a loan of the batch queries the model off another context than a single loan"
            );
        }
        _assertPoolNotShort();
    }

    function test_borrowMultiple_eachLoanQueriesTheModelAsASingleLoanWould() public virtual {
        uint256 snap = vm.snapshotState();
        for (uint256 c; c < 4; ++c) {
            _assertEachLoanQueriesTheModelAsASingleLoanWould(
                Knobs({
                    isToken0: c % 2 == 0,
                    n: 3 + 2 * c,
                    feePips: 100,
                    lend: 0,
                    defaultCaps: c >= 2,
                    warpDays: 0,
                    sameTick: c == 1,
                    seed: uint256(keccak256(abi.encode("queries", c)))
                }),
                37 + 101 * c,
                true
            );
            vm.revertToState(snap);
        }
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_borrowMultiple_eachLoanQueriesTheModelAsASingleLoanWould(
        uint256 seed,
        uint8 nRaw,
        bool isToken0,
        bool sameTick,
        bool defaultCaps,
        uint16 daysRaw
    ) public virtual {
        _assertEachLoanQueriesTheModelAsASingleLoanWould(
            Knobs({
                isToken0: isToken0,
                n: _bound(nRaw, 2, 12),
                feePips: 100,
                lend: 0,
                defaultCaps: defaultCaps,
                warpDays: 0,
                sameTick: sameTick,
                seed: seed
            }),
            _bound(daysRaw, 1, 400),
            false
        );
    }

    function _isFloorQuote(Vm.AccountAccess memory access) internal pure returns (bool is_) {
        if (access.kind != VmSafe.AccountAccessKind.DelegateCall || access.data.length < 4) return false;
        bytes4 selector = bytes4(access.data);
        is_ = selector == FeesLib.getAmountInAtSolvedD.selector
            || selector == FeesLib.getAmountInAndBasisAtSolvedD.selector
            || selector == FeesLib.getAmountInOnBasis.selector;
    }

    function _floorQuotes(Vm.AccountAccess[] memory accesses) internal pure returns (bytes[] memory quotes_) {
        uint256 n;
        for (uint256 i; i < accesses.length; ++i) {
            if (_isFloorQuote(accesses[i])) ++n;
        }
        quotes_ = new bytes[](n);
        n = 0;
        for (uint256 i; i < accesses.length; ++i) {
            if (_isFloorQuote(accesses[i])) quotes_[n++] = accesses[i].data;
        }
    }

    function _argsOf(bytes memory call) internal pure returns (bytes memory args_) {
        args_ = new bytes(call.length - 4);
        for (uint256 i; i < args_.length; ++i) {
            args_[i] = call[i + 4];
        }
    }

    function _floorTerms(bytes memory call) internal view returns (FloorTerms memory terms_) {
        if (bytes4(call) == FeesLib.getAmountInOnBasis.selector) {
            (terms_.curve, terms_.basis, terms_.isToken0Out, terms_.amountOut, terms_.fees) = abi.decode(
                _argsOf(call), (CryptoSwapMath.CurveState, CryptoSwapMath.CurveState, bool, uint128, FeeParams)
            );
        } else {
            uint256 solvedD;
            (terms_.curve, terms_.isToken0Out, terms_.amountOut, terms_.fees, solvedD) =
                abi.decode(_argsOf(call), (CryptoSwapMath.CurveState, bool, uint128, FeeParams, uint256));
            terms_.basis = PriceEma.executionBasisAtSolvedD(
                terms_.curve, terms_.isToken0Out, terms_.fees.priceBuy, terms_.fees.priceSell, solvedD
            );
        }
        (bool priced, bytes memory quote) = address(FeesLib).staticcall(call);
        terms_.priced = priced;
        if (!priced) return terms_;
        if (bytes4(call) == FeesLib.getAmountInAndBasisAtSolvedD.selector) {
            CryptoSwapMath.CurveState memory handedBack;
            (terms_.amountIn, handedBack) = abi.decode(quote, (uint128, CryptoSwapMath.CurveState));
            assertEq(abi.encode(handedBack), abi.encode(terms_.basis), "the first floor hands back its own basis");
        } else {
            terms_.amountIn = abi.decode(quote, (uint128));
        }
    }

    function _assertSameFloorTerms(FloorTerms memory b, FloorTerms memory s) internal pure {
        assertEq(abi.encode(b.curve), abi.encode(s.curve), "a loan of the batch floors on another curve state");
        assertEq(abi.encode(b.basis), abi.encode(s.basis), "a loan of the batch floors on another execution basis");
        assertEq(b.isToken0Out, s.isToken0Out, "a loan of the batch floors another swap direction");
        assertEq(uint256(b.amountOut), uint256(s.amountOut), "a loan of the batch floors another amount");
        assertEq(abi.encode(b.fees), abi.encode(s.fees), "a loan of the batch floors on other fee terms");
        assertEq(b.priced, s.priced, "a loan of the batch and a single loan disagree on whether the floor prices");
        assertEq(uint256(b.amountIn), uint256(s.amountIn), "a loan of the batch floors at another swap cost");
    }

    function _assertEachLoanPricesItsCostFloorAsASingleLoanWould(
        Knobs memory k,
        uint256 warpDays,
        uint24 surchargePips,
        uint16 kinkBps,
        int24 seasonOffset
    ) internal returns (uint256 quotes_) {
        factory.setUtilizationFee(surchargePips, kinkBps, _only());
        _fundAlice();
        _prepare(k);
        _seasonSideAt(k.isToken0, warpDays, seasonOffset);
        assertNotEq(
            k.isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1(), RAY, "the multiplier moved"
        );
        LoanParams[] memory lps = _loans(k);
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        Book memory s = _singles(k.isToken0, lps);
        bytes[] memory single = _floorQuotes(vm.stopAndReturnStateDiff());
        vm.revertToState(snap);
        vm.startStateDiffRecording();
        Book memory m = _multi(k.isToken0, lps);
        bytes[] memory batch = _floorQuotes(vm.stopAndReturnStateDiff());
        assertEq(m.ok, s.ok, "floors: the batch and the sequence disagree on acceptance");
        if (!m.ok) assertEq(m.err, s.err, "floors: the batch and the sequence refuse on different errors");
        assertEq(batch.length, single.length, "the batch and the sequence price a different number of cost floors");
        for (uint256 i; i < batch.length; ++i) {
            bytes4 expected = lps.length == 1
                ? FeesLib.getAmountInAtSolvedD.selector
                : i == 0 ? FeesLib.getAmountInAndBasisAtSolvedD.selector : FeesLib.getAmountInOnBasis.selector;
            assertEq(bytes4(batch[i]), expected, "a loan of the batch quotes its floor through another door");
            assertEq(bytes4(single[i]), FeesLib.getAmountInAtSolvedD.selector, "a single loan quotes its floor");
            _assertSameFloorTerms(_floorTerms(batch[i]), _floorTerms(single[i]));
        }
        _assertPoolNotShort();
        quotes_ = batch.length;
    }

    function test_borrowMultiple_eachLoanPricesItsCostFloorAsASingleLoanWould() public virtual {
        uint256 snap = vm.snapshotState();
        for (uint256 c; c < 4; ++c) {
            uint256 quotes = _assertEachLoanPricesItsCostFloorAsASingleLoanWould(
                Knobs({
                    isToken0: c % 2 == 1,
                    n: 4 + 3 * c,
                    feePips: 100,
                    lend: c < 2 ? uint128(300_000e18 + 7_654_321e9 * c) : 0,
                    defaultCaps: c == 3,
                    warpDays: 0,
                    sameTick: c == 2,
                    seed: uint256(keccak256(abi.encode("floors", c)))
                }),
                53 + 97 * c,
                uint24(41_777 + 13_331 * c),
                uint16(10_000 + 137 * c),
                50
            );
            assertGe(quotes, 2, "the batch priced the floors of several loans");
            vm.revertToState(snap);
        }
    }

    function _onCurve(uint8 curveRaw) internal {
        uint256 curve = curveRaw % 5;
        if (curve == 0) _reopenOnCurve(uint64(MIN_A), uint64(MIN_GAMMA));
        else if (curve == 1) _reopenOnCurve(uint64(MAX_A), uint64(MIN_GAMMA));
        else if (curve == 2) _reopenOnCurve(uint64(MIN_A), uint64(MAX_GAMMA));
        else if (curve == 3) _reopenOnCurve(uint64(MAX_A), uint64(MAX_GAMMA / 2));
    }

    function test_borrowMultiple_eachLoanPricesItsCostFloorAsASingleLoanWouldOnFiveCurves() public virtual {
        uint256 snap = vm.snapshotState();
        for (uint256 c; c < 5; ++c) {
            _onCurve(uint8(c));
            uint256 quotes = _assertEachLoanPricesItsCostFloorAsASingleLoanWould(
                Knobs({
                    isToken0: c % 2 == 0,
                    n: 5 + c,
                    feePips: 100,
                    lend: c < 3 ? uint128(200_000e18 + 3_141_592e9 * c) : 0,
                    defaultCaps: c == 2,
                    warpDays: 0,
                    sameTick: c == 4,
                    seed: uint256(keccak256(abi.encode("curves", c)))
                }),
                41 + 89 * c,
                uint24(37_771 + 11_113 * c),
                uint16(10_000 + 97 * c),
                9
            );
            assertGe(quotes, 2, "the batch priced the floors of several loans");
            vm.revertToState(snap);
        }
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_borrowMultiple_eachLoanPricesItsCostFloorAsASingleLoanWould(
        uint256 seed,
        uint8 nRaw,
        bool isToken0,
        bool sameTick,
        bool defaultCaps,
        uint16 daysRaw,
        uint24 surchargeRaw,
        uint16 kinkRaw,
        uint128 lendRaw,
        uint8 curveRaw
    ) public virtual {
        _onCurve(curveRaw);
        _assertEachLoanPricesItsCostFloorAsASingleLoanWould(
            Knobs({
                isToken0: isToken0,
                n: _bound(nRaw, 1, 12),
                feePips: 100,
                lend: lendRaw % 3 == 0 ? 0 : uint128(_bound(lendRaw, 1e18, isToken0 ? 1_400_000e18 : 700_000e18)),
                defaultCaps: defaultCaps,
                warpDays: 0,
                sameTick: sameTick,
                seed: seed
            }),
            _bound(daysRaw, 1, 400),
            uint24(_bound(surchargeRaw, 0, 99_900)),
            uint16(_bound(kinkRaw, 10_000, 11_000)),
            9
        );
    }

    function checkBackingExternal(string memory where) external {
        _check(where);
    }

    function _lendTheSupplyOutInABatch() internal {
        _onCurve(3);
        _assertEachLoanPricesItsCostFloorAsASingleLoanWould(
            Knobs({
                isToken0: true,
                n: 4,
                feePips: 100,
                lend: 1_399_999e18 + 773_676_290,
                defaultCaps: false,
                warpDays: 0,
                sameTick: false,
                seed: 3655
            }),
            78,
            4,
            10_014,
            9
        );
    }

    function _seniorClaimsOnCash(bool isToken0) internal view returns (uint256 claims_) {
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,, uint256 fillClaimsOwed) =
            _v().getSideLedger(isToken0);
        claims_ = uint256(orderBalance) + collateralBalance + supplyBalance + fillClaimsOwed
            + _v().getRealizedFeeReserve(isToken0);
    }

    function _assertTheSupplyIsLentOut() internal view {
        (uint256 reserve0,) = _v().getReserves();
        assertGt(_v().getTotalBorrowed0(), reserve0, "the debt reaches past the reserve into the supply");
        assertLt(token0.balanceOf(address(pair)), _seniorClaimsOnCash(true), "the cash sits below the senior claims");
    }

    function _repayEveryLoan() internal {
        IUniPoolPairViews views = IUniPoolPairViews(address(pair));
        uint256 next = LoanId.unwrap(_v().getNextLoanId());
        for (uint256 id = 1; id < next; ++id) {
            LoanId loanId = LoanId.wrap(id);
            if (!LoanBook.getIsLoanActive(views, loanId)) continue;
            LoanInfo memory loan = LoanBook.getLoan(views, loanId);
            bytes memory batch = LoanBook.batchOf(address(pair), loanId);
            vm.prank(loan.owner);
            (bool repaid,, bytes memory kept) = pair.repay(
                RepayParams({
                    loanId: loanId,
                    amount: loan.amount,
                    to: loan.owner,
                    deadline: uint40(block.timestamp),
                    requireCash: false,
                    callbackData: ""
                }),
                batch
            );
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            assertTrue(repaid, "the loan is repaid, not liquidated");
        }
    }

    function test_borrowMultiple_lendingTheSupplyOutLeavesTheCashBelowTheSeniorClaimsYetFullyBacked() public virtual {
        _lendTheSupplyOutInABatch();
        _assertTheSupplyIsLentOut();
        assertEq(_S(true), 0, "the cash and the debt back every claim to the wei");
        _check("the supply lent out by a batch");
    }

    function _assertTheLentOutSupplyExitsWithItsPrincipalOnceEveryLoanIsRepaid() internal {
        _lendTheSupplyOutInABatch();
        _assertTheSupplyIsLentOut();
        (,, uint128 principal,,,) = _v().getSideLedger(true);
        _repayEveryLoan();
        assertEq(_v().getTotalBorrowed0(), 0, "no debt is left");
        uint256 before = token0.balanceOf(address(this));
        pair.unlendShares(true, _v().getSupplyPositionSharesOf(address(this), true), address(this));
        assertGe(token0.balanceOf(address(this)) - before, principal, "the lender gets back at least its principal");
        assertEq(_v().getSupplyPositionSharesOf(address(this), true), 0, "the lender holds no share left");
        (,, uint128 supplyLeft,,,) = _v().getSideLedger(true);
        assertEq(supplyLeft, 0, "no supply is left");
        _check("the lender's whole exit");
    }

    function test_borrowMultiple_oneWeiLeakedFromTheLentOutSupplyTripsTheBackingCheck() public virtual {
        _lendTheSupplyOutInABatch();
        _assertTheSupplyIsLentOut();
        assertEq(_S(true), 0, "the cash and the debt back every claim to the wei");
        vm.prank(address(pair));
        token0.transfer(address(0xdead), 1);
        assertEq(_S(true), -1, "the leaked wei leaves the side one wei short");
        assertEq(_X(true), -1, "the leaked wei leaves the side one wei short of its claims");
        vm.expectRevert(bytes("S0 < 0 @one wei leaked: -1 < 0"));
        this.checkBackingExternal("one wei leaked");
    }

    function testFuzz_borrow_eachLoanCoversTheSwapOfItsOwnAmount(
        uint256 seed,
        bool isToken0,
        bool defaultCaps,
        uint16 daysRaw
    ) public {
        Knobs memory k = Knobs({
            isToken0: isToken0,
            n: 1,
            feePips: 100,
            lend: 0,
            defaultCaps: defaultCaps,
            warpDays: _bound(daysRaw, 0, 400),
            sameTick: false,
            seed: seed
        });
        _fundAlice();
        _prepare(k);
        LoanParams[] memory lps = _loans(k);
        uint256 start = vm.snapshotState();
        Book memory s = _singles(k.isToken0, lps);
        if (s.ok) _assertEachLoanCoversItsOwnSwapWhereItBooks(start, k.isToken0, lps, s.infos);
    }
}

contract UniPoolPairBorrowMultipleEquivalenceFuzzTest is UniPoolPairBorrowMultipleEquivalenceFuzz {
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_borrowMultiple_loansMatchSequentialSingleLoansOverABacklog(
        uint256 seed,
        uint8 nRaw,
        uint8 firstRaw,
        bool second,
        uint128 dumpRaw,
        bool isToken0
    ) public {
        (Book memory s, Book memory m) = _runBacklog(seed, nRaw, firstRaw, second, dumpRaw, isToken0);
        assertEq(m.ok, s.ok, "over a backlog: the batch and the sequence disagree on acceptance");
        if (m.ok) _assertSameLoans(s, m);
        else assertEq(m.err, s.err, "over a backlog: the batch and the sequence refuse on different errors");
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_borrowMultiple_loansMatchSequentialSingleLoansOverASameSideBacklog(
        uint256 seed,
        uint8 nRaw,
        uint8 firstRaw,
        bool second,
        uint128 dumpRaw
    ) public {
        (Book memory s, Book memory m) = _runBacklog(seed, nRaw, firstRaw, second, dumpRaw, true);
        assertEq(m.ok, s.ok, "same-side backlog: the batch and the sequence disagree on acceptance");
        if (m.ok) _assertSameLoans(s, m);
        else assertEq(m.err, s.err, "same-side backlog: the batch and the sequence refuse on different errors");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_borrowMultiple_lentOutSupplyExitsWithItsPrincipalOnceEveryLoanIsRepaid() public {
        _assertTheLentOutSupplyExitsWithItsPrincipalOnceEveryLoanIsRepaid();
    }
}

contract UniPoolPairBorrowMultipleEquivalence6x18FuzzTest is UniPoolPairBorrowMultipleEquivalenceFuzz {
    function _decimals() internal pure override returns (uint8 d0_, uint8 d1_) {
        (d0_, d1_) = (6, 18);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_borrowMultiple_lentOutSupplyExitsWithItsPrincipalOnceEveryLoanIsRepaid() public {
        _assertTheLentOutSupplyExitsWithItsPrincipalOnceEveryLoanIsRepaid();
    }
}

contract UniPoolPairBorrowMultipleEquivalence18x6FuzzTest is UniPoolPairBorrowMultipleEquivalenceFuzz {
    function _decimals() internal pure override returns (uint8 d0_, uint8 d1_) {
        (d0_, d1_) = (18, 6);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_borrowMultiple_lentOutSupplyExitsWithItsPrincipalOnceEveryLoanIsRepaid() public {
        _assertTheLentOutSupplyExitsWithItsPrincipalOnceEveryLoanIsRepaid();
    }
}
