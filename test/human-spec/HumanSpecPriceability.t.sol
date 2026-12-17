// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    Order,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MAX_A, MAX_GAMMA, MAX_X, MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { HumanSpecLpFlashParamsFixture } from "./HumanSpecLpFlashParams.t.sol";

using LoanBook for IUniPoolPair;

abstract contract HumanSpecPriceabilityFixture is HumanSpecLpFlashParamsFixture {
    using FixedPointMathLib for uint256;

    struct Refusal {
        bool found;
        uint256 amount;
        uint8 wouldBe;
        bool lastLp;
        uint256 rounds;
    }

    uint8 internal constant PRICED = 0;
    uint8 internal constant OUT_OF_RATIO = 1;
    uint8 internal constant OUT_OF_BOUNDS = 2;

    function _status() internal view returns (uint8 status_) {
        status_ = _p().getCurveStatus();
    }

    function _statusName(uint8 status) internal pure returns (string memory name_) {
        name_ = status == PRICED ? "priced" : status == OUT_OF_RATIO ? "out of ratio" : "out of bounds";
    }

    function _classify(uint256 reserve0, uint256 reserve1) internal view returns (uint8 status_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 prec0, uint64 prec1) = _p().getCurveParams();
        uint256 value0 = reserve0 * prec0;
        uint256 value1 = (reserve1 * prec1).fullMulDiv(priceScale, 1e18);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return OUT_OF_BOUNDS;
        (uint256 d, bool ok) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
        if (ok) return PRICED;
        status_ = d == 0 ? OUT_OF_RATIO : OUT_OF_BOUNDS;
    }

    function _assertClassifierReadsThePair() internal view {
        (uint256 r0, uint256 r1) = _p().getReserves();
        assertEq(_classify(r0, r1), _status(), "the test reads the committed curve as the pair does");
    }

    function _loansOpen() internal view returns (bool open_) {
        open_ = _p().getLowestTick0() != type(int24).max || _p().getLowestTick1() != type(int24).max;
    }

    function _sideOf(Shape memory s) internal pure returns (bool side_) {
        side_ = (s.curve >> 1) % 2 == 0;
    }

    function _settle() internal {
        try pair.stabilize() { } catch { }
    }

    function _postBurn(uint256 lpAmount) internal view returns (uint8 status_, bool lastLp_) {
        uint256 supply = _p().getLPSupply();
        uint256 locked = _p().getLockedLiquidity();
        (,, uint24 burnFee) = _p().getFeesPips();
        uint256 numerator = lpAmount;
        uint256 denominator = supply;
        if (lpAmount < (supply > locked ? supply - locked : 0)) {
            numerator = lpAmount * (PIPS - burnFee);
            denominator = supply * PIPS;
        } else {
            lastLp_ = true;
        }
        (uint256 r0, uint256 r1) = _p().getReserves();
        status_ = _classify(r0 - r0.fullMulDiv(numerator, denominator), r1 - r1.fullMulDiv(numerator, denominator));
    }

    function _probeBurnLeaves(address who, uint256 lpAmount) internal returns (bool ok_, bytes4 err_, uint8 after_) {
        uint256 snap = vm.snapshotState();
        (ok_,,, err_) = _burn(who, lpAmount);
        if (ok_) after_ = _status();
        vm.revertToStateAndDelete(snap);
    }

    function _swapTry(bool isToken0Out, uint256 amountIn) internal returns (bool ok_, bytes4 err_) {
        if (amountIn == 0 || amountIn > type(uint128).max) return (false, bytes4(0));
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: arb, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _swapProbe(bool isToken0Out, uint256 amountIn) internal returns (bool ok_, bytes4 err_, uint8 after_) {
        uint256 snap = vm.snapshotState();
        (ok_, err_) = _swapTry(isToken0Out, amountIn);
        if (ok_) after_ = _status();
        vm.revertToStateAndDelete(snap);
    }

    function _fillTry(bool isToken0Out, int24 tick, uint256 amountIn) internal returns (bool ok_, bytes4 err_) {
        if (amountIn == 0 || amountIn > type(uint128).max) return (false, bytes4(0));
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: uint128(amountIn), amountOut: 0, to: arb })
        ) returns (
            uint128, uint128
        ) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _fillProbe(bool isToken0Out, int24 tick, uint256 amountIn)
        internal
        returns (bool ok_, bytes4 err_, uint8 after_)
    {
        uint256 snap = vm.snapshotState();
        (ok_, err_) = _fillTry(isToken0Out, tick, amountIn);
        if (ok_) after_ = _status();
        vm.revertToStateAndDelete(snap);
    }

    function _donateTry(address who, bool isToken0, uint256 amount) internal returns (bool ok_, bytes4 err_) {
        if (amount == 0 || amount > type(uint128).max) return (false, bytes4(0));
        MockERC20Flex token = isToken0 ? token0 : token1;
        token.mint(who, amount);
        vm.startPrank(who);
        token.approve(address(pair), type(uint256).max);
        try pair.repegDonate(isToken0 ? uint128(amount) : 0, isToken0 ? 0 : uint128(amount)) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    /// @dev The largest swap of `isToken0Out` the pair still takes, found to the wei, then committed: the curve
    /// sits on the edge of the domain where it still gives a price.
    function _edgeSwap(bool isToken0Out) internal returns (bool ok_, uint256 accepted_) {
        accepted_ = _reserveIn(isToken0Out) / 1000 + 1;
        uint256 refused = _reserveIn(isToken0Out) * 1e9;
        (bool small,,) = _swapProbe(isToken0Out, accepted_);
        (bool huge,,) = _swapProbe(isToken0Out, refused);
        if (!small || huge) return (false, 0);
        while (refused - accepted_ > 1) {
            uint256 mid = accepted_ + (refused - accepted_) / 2;
            (bool ok,,) = _swapProbe(isToken0Out, mid);
            if (ok) accepted_ = mid;
            else refused = mid;
        }
        (ok_,) = _swapTry(isToken0Out, accepted_);
    }

    function _maxRatesOn(bool isToken0) internal {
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

    function _ageStep(bool isToken0) internal view returns (uint256 step_) {
        uint256 rate = isToken0 ? _p().calcVariableInterestRate0() : _p().calcVariableInterestRate1();
        if (rate == 0) return 0;
        step_ = FixedPointMathLib.min(FixedPointMathLib.max(uint256(12 hours) * 1e28 / rate, 1), 365 days);
    }

    function _liquidateNow() internal returns (LiquidationResult memory r_) {
        vm.prank(stranger);
        r_ = pair.liquidate(1000);
    }

    function _probeLiquidate() internal returns (LiquidationResult memory r_) {
        uint256 snap = vm.snapshotState();
        r_ = _liquidateNow();
        vm.revertToStateAndDelete(snap);
    }

    function _closeEveryLoan() internal {
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_p().getIsLoanActive(theBorrowerLoans[i])) continue;
            (bool ok,,) = _repayLoan(theBorrower, theBorrowerLoans[i]);
            assertTrue(ok, "the borrower repays his loan");
        }
    }

    function _activeLoans() internal view returns (uint256 open_, uint256 principal_, uint256 collateral_) {
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_p().getIsLoanActive(theBorrowerLoans[i])) continue;
            LoanInfo memory info = _p().getLoan(theBorrowerLoans[i]);
            ++open_;
            principal_ += info.amount;
            collateral_ += info.collateral;
        }
    }
}

abstract contract HumanSpecBurnUnpriceableFixture is HumanSpecPriceabilityFixture {
    function _openWithALoan(Shape memory s, bool side) internal returns (bool ok_) {
        _openFresh(s, 2_000_000, 1_000_000);
        _setLendFactor(side, PairConstants.MAX_LEND_FACTOR_BPS);
        uint256 unit = _unit(side);
        if (_lend(theLender, side, 5 * unit) == 0) {
            why = "the lend of 5 did not land";
            return false;
        }
        (ok_,) = _borrowExact(theBorrower, side, FixedPointMathLib.max(unit, _minAmount(side)));
        if (!ok_) why = "the loan of 1 did not land";
    }

    function _chainedBurnsUntilRefused() internal returns (Refusal memory r_) {
        for (uint256 round; round < 12; ++round) {
            uint256 held = _lpOf(lp);
            uint256 amount = held - held / 1000;
            _settle();
            (uint8 wouldBe, bool lastLp) = _postBurn(amount);
            (bool ok,,, bytes4 err) = _burn(lp, amount);
            if (ok) {
                ++r_.rounds;
                continue;
            }
            if (err != IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector) return _firstLimitBelow(r_, amount);
            (r_.found, r_.amount, r_.wouldBe, r_.lastLp) = (true, amount, wouldBe, lastLp);
            return r_;
        }
        why = "twelve chained burns were never refused";
    }

    /// @dev The chained burn hit another limit: the first limit a growing burn meets from this state, found by
    /// bisection. The price rule is reached only when it binds before the others.
    function _firstLimitBelow(Refusal memory r_, uint256 refusedAmount) internal returns (Refusal memory) {
        uint256 lo;
        uint256 hi = refusedAmount;
        (,,, bytes4 errAbove) = _probeBurn(lp, hi);
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (bool ok,,, bytes4 err) = _probeBurn(lp, mid);
            if (ok) lo = mid;
            else (hi, errAbove) = (mid, err);
        }
        if (errAbove != IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector) {
            why = string.concat(
                "a growing burn meets another limit first ",
                errAbove == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector
                    ? "(borrowed <= borrowable)"
                    : errAbove == IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector
                        ? "(a side's payout rounds to zero)"
                        : vm.toString(abi.encodePacked(errAbove))
            );
            return r_;
        }
        _settle();
        (r_.wouldBe, r_.lastLp) = _postBurn(hi);
        (r_.found, r_.amount) = (true, hi);
        return r_;
    }

    function _findSmallerBurn(uint256 refused, bool loans) internal returns (uint256 passed_) {
        for (uint256 k = 1; k < 64 && passed_ == 0; ++k) {
            uint256 amount = refused >> k;
            if (amount == 0) break;
            (bool ok,, uint8 left) = _probeBurnLeaves(lp, amount);
            if (!ok) continue;
            passed_ = amount;
            if (loans) assertEq(left, PRICED, "with a loan open, an admitted burn leaves the curve priced");
            else assertTrue(left != OUT_OF_RATIO, "an admitted burn never leaves the curve out of ratio");
        }
    }

    function _smallerBurnPasses(uint256 refused, bool loans) internal returns (uint256 passed_) {
        passed_ = _findSmallerBurn(refused, loans);
        assertGt(passed_, 0, "the same LP can burn a smaller amount");
    }

    /// @dev Loans open: the chained burns end on one the price rule refuses; a smaller burn passes; once every loan
    /// is closed the refused burn passes where nobody is harmed, and the last LP always takes everything back.
    function _loanOpenScenario(Shape memory s) internal returns (bool exercised_) {
        bool side = _sideOf(s);
        if (!_openWithALoan(s, side)) return false;
        assertTrue(_loansOpen(), "a loan is open");
        assertEq(_status(), PRICED, "the pool starts priced");
        _assertClassifierReadsThePair();
        {
            (uint256 g0, uint256 g1) = _p().getReserves();
            console2.log("BURN-LOAN|start: reserves, LP held", g0, g1, _lpOf(lp));
        }
        Refusal memory r = _chainedBurnsUntilRefused();
        if (!r.found) return false;
        assertTrue(r.wouldBe != PRICED, "the refused burn would leave the curve without a price");
        assertEq(_status(), PRICED, "the refused burn leaves the curve priced");
        assertTrue(_loansOpen(), "the loan is still open");
        _logRefusal(r, _smallerBurnPasses(r.amount, true));
        _closeEveryLoan();
        assertFalse(_loansOpen(), "every loan is closed");
        _refusedBurnOnceLoansClose(r.amount);
        (bool ok,,,) = _burn(lp, _lpOf(lp));
        assertTrue(ok, "loan-free, the last LP takes everything back: nobody stays behind");
        exercised_ = true;
    }

    function _logRefusal(Refusal memory r, uint256 smaller) internal view {
        (uint256 r0, uint256 r1) = _p().getReserves();
        console2.log(
            string.concat("BURN-LOAN|refused burn would leave the curve ", _statusName(r.wouldBe)),
            r.rounds,
            r.amount,
            _lpOf(lp)
        );
        console2.log("BURN-LOAN|reserves before it, smaller burn that passes", r0, r1, smaller);
    }

    function _refusedBurnOnceLoansClose(uint256 amount) internal {
        _settle();
        (uint8 wouldBe, bool lastLp) = _postBurn(amount);
        (bool ok, bytes4 err, uint8 left) = _probeBurnLeaves(lp, amount);
        if (wouldBe == OUT_OF_RATIO && !lastLp) {
            assertFalse(ok, "loan-free, a burn leaving the curve out of ratio stays refused while someone stays");
            assertEq(err, IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector, "by the price rule");
        } else {
            assertTrue(ok, "loan-free, the refused burn passes: it leaves nobody without a price");
            assertEq(left, wouldBe, "and leaves the curve as predicted");
        }
        console2.log(
            string.concat("BURN-LOAN|loans closed, the refused burn would leave ", _statusName(wouldBe)), ok ? 1 : 0
        );
    }

    /// @dev No loan, another LP stays: on the ratio edge the integer shrink of a near-total burn can classify out of
    /// ratio; the rule refuses exactly those burns. `smaller_` is the largest power-of-two fraction of the first
    /// refused burn that passes, zero when the edge is so sharp that every shrink tips the curve out of ratio.
    function _otherLpScenario(Shape memory s) internal returns (bool exercised_, uint256 smaller_) {
        bool side = _sideOf(s);
        _openFresh(s, 2700, 2700);
        (uint256 dinaLp,,) = _mintShare(dina, 1, 1000);
        if (dinaLp == 0) {
            why = "the second LP could not mint";
            return (false, 0);
        }
        (bool edged, uint256 edge) = _edgeSwap(side);
        if (!edged) {
            why = "the edge swap did not land";
            return (false, 0);
        }
        assertEq(_status(), PRICED, "the edge state is priced");
        assertFalse(_loansOpen(), "no loan is open");
        _assertClassifierReadsThePair();
        uint256 held = _lpOf(lp);
        (uint256 admitted, uint256 fenced, uint256 firstFenced) = _scanNearTotalBurns(held);
        console2.log("BURN-OTHER-LP|edge swap in, burns admitted, burns refused", edge, admitted, fenced);
        if (fenced == 0) {
            why = "no burn of the window would leave the curve out of ratio";
            return (false, 0);
        }
        smaller_ = _findSmallerBurn(firstFenced, false);
        console2.log("BURN-OTHER-LP|first refused burn, LP held, smaller burn that passes", firstFenced, held, smaller_);
        exercised_ = true;
    }

    function _scanNearTotalBurns(uint256 held)
        internal
        returns (uint256 admitted_, uint256 fenced_, uint256 firstFenced_)
    {
        for (uint256 i; i < 450; ++i) {
            uint256 amount = held - held / (100 * 10 ** (i / 150)) + i % 150;
            if (_nearTotalBurnAdmitted(amount)) {
                ++admitted_;
            } else {
                if (fenced_ == 0) firstFenced_ = amount;
                ++fenced_;
            }
        }
    }

    function _nearTotalBurnAdmitted(uint256 amount) internal returns (bool ok_) {
        (uint8 wouldBe, bool lastLp) = _postBurn(amount);
        assertFalse(lastLp, "another LP stays");
        bytes4 err;
        uint8 left;
        (ok_, err, left) = _probeBurnLeaves(lp, amount);
        if (ok_) {
            assertTrue(left != OUT_OF_RATIO, "an admitted burn never leaves the curve out of ratio");
            assertEq(left, wouldBe, "an admitted burn leaves the curve as predicted");
        } else {
            assertEq(err, IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector, "only the price rule refuses");
            assertEq(wouldBe, OUT_OF_RATIO, "it refuses exactly the burns that would leave the curve out of ratio");
        }
    }

    /// @dev Any burn: refused for the price only when the burn would leave the curve without one where that harms
    /// whoever stays; a burn that leaves the curve priced is never refused for it.
    function _controlBurns(Shape memory s, uint256 seed, uint256 draws, bool seasoned)
        internal
        returns (uint256 priced_, uint256 refused_)
    {
        if (seasoned) _openSeasoned(s);
        else _openFresh(s, 2700, 1350);
        for (uint256 k; k < draws; ++k) {
            uint256 held = _lpOf(lp);
            if (held == 0) break;
            uint256 r = uint256(keccak256(abi.encode(seed, k)));
            (bool priced, bool refused) = _controlDraw(
                r % 3 == 0 ? held - (held >> _bound(r >> 8, 1, 40)) : _bound(r >> 8, 1, held - held / 1000 + 1)
            );
            if (priced) ++priced_;
            if (refused) ++refused_;
        }
    }

    function _controlDraw(uint256 amount) internal returns (bool priced_, bool refused_) {
        _settle();
        bool loans = _loansOpen();
        (uint8 wouldBe, bool lastLp) = _postBurn(amount);
        (bool ok,,, bytes4 err) = _burn(lp, amount);
        refused_ = err == IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector;
        if (refused_) {
            assertTrue(wouldBe != PRICED, "refused for the price only when the burn would leave none");
            assertTrue(
                loans || (wouldBe == OUT_OF_RATIO && !lastLp), "refused for the price only when it harms whoever stays"
            );
        }
        if (wouldBe == PRICED) {
            assertFalse(refused_, "a burn that leaves the curve priced is never refused for the price");
        }
        if (ok) {
            assertEq(_status(), wouldBe, "the burn leaves the curve as predicted");
            if (loans) assertEq(wouldBe, PRICED, "with a loan open, an admitted burn leaves the curve priced");
            if (!lastLp) {
                assertTrue(
                    wouldBe != OUT_OF_RATIO, "while another LP stays, an admitted burn never leaves it out of ratio"
                );
            }
            priced_ = wouldBe == PRICED;
        }
    }

    function _controlScenario(Shape memory s) internal returns (bool exercised_) {
        uint256 seed = uint256(keccak256(abi.encode(s.curve, s.fee, s.decimals0, s.decimals1)));
        (uint256 priced, uint256 refused) = _controlBurns(s, seed, 8, true);
        console2.log("BURN-CONTROL|burns that left the curve priced, burns refused for the price", priced, refused);
        exercised_ = priced != 0;
        if (!exercised_) why = "no burn left the curve priced";
    }

    function _dustLeft(Shape memory s, uint256 units, uint256 otherLpPerMille) internal returns (bool exercised_) {
        _openFresh(s, units, units);
        (uint256 otherLp,,) = _mintShare(dina, otherLpPerMille, 1000);
        if (otherLp == 0) {
            why = "the second LP could not mint";
            return false;
        }
        assertFalse(_loansOpen(), "no loan is open");
        assertEq(_status(), PRICED, "the pool starts priced");
        (bool ok,,, bytes4 err) = _burn(lp, _lpOf(lp));
        assertTrue(
            ok,
            string.concat(
                "no loan open: a burn leaving only dust passes while another LP stays ",
                vm.toString(abi.encodePacked(err))
            )
        );
        if (_status() == PRICED) {
            why = "the share left still has a price";
            return false;
        }
        assertEq(_status(), OUT_OF_BOUNDS, "the burn leaves too little for a price, never out of ratio");
        assertEq(_lpOf(dina), otherLp, "the other LP keeps its whole share");
        _lpLeftBehindExitsWithoutFee(otherLp);
        exercised_ = true;
    }

    function _lpLeftBehindExitsWithoutFee(uint256 held) internal returns (uint256 out0_, uint256 out1_) {
        (bool ok, uint256 paid0, uint256 paid1, bytes4 err) = _probeBurn(dina, held);
        assertTrue(
            ok, string.concat("the LP left behind exits a curve without a price ", vm.toString(abi.encodePacked(err)))
        );
        uint256 snap = vm.snapshotState();
        _setBurnFee(0);
        (, uint256 free0, uint256 free1,) = _burn(dina, held);
        vm.revertToStateAndDelete(snap);
        assertEq(paid0, free0, "as the last LP it pays no burn fee (token0)");
        assertEq(paid1, free1, "as the last LP it pays no burn fee (token1)");
        (uint256 before0, uint256 before1) = _p().getReserves();
        (, out0_, out1_,) = _burn(dina, held);
        (uint256 left0, uint256 left1) = _p().getReserves();
        assertEq(out0_, paid0, "it receives what the probe paid (token0)");
        assertEq(out1_, paid1, "it receives what the probe paid (token1)");
        assertEq(before0 - left0, out0_, "everything it receives leaves the pool (token0)");
        assertEq(before1 - left1, out1_, "everything it receives leaves the pool (token1)");
        assertGt(out0_, 0, "it takes its share back (token0)");
        assertGt(out1_, 0, "it takes its share back (token1)");
        assertEq(_p().getLPSupply(), _p().getLockedLiquidity(), "only the lock is left");
    }

    function _dustLeftScenario(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _dustLeft(s, 10, 1);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecBurnUnpriceableTest is HumanSpecBurnUnpriceableFixture {
    uint256 internal constant LOAN_SHAPES_UNREACHED = 5;
    uint256 internal constant OTHER_LP_SHAPES_UNREACHED = 11;
    uint256 internal constant OTHER_LP_KNIFE_EDGES = 0;

    function test_burn_loansOpen_unpriceableBurnRefused_smallerPasses_passesOnceLoansClose_tenCurves() public {
        uint256 reached = _census(_loanOpenScenario, "burn, loans open, would leave no price", 6);
        assertEq(CURVES + 6 - reached, LOAN_SHAPES_UNREACHED, "shapes where the refusal cannot be reached");
    }

    function test_burn_otherLpStays_outOfRatioBurnRefused_smallerPasses_tenCurves() public {
        string memory name = "burn, another LP stays, would leave out of ratio";
        uint256 reached;
        uint256 knifeEdges;
        for (uint256 i; i < CURVES + 6; ++i) {
            Shape memory s = _censusShape(name, i);
            why = "";
            uint256 snap = vm.snapshotState();
            (bool ok, uint256 smaller) = _otherLpScenario(s);
            string memory reason =
                ok ? (smaller == 0 ? "|every smaller burn tips it too" : "") : string.concat("|", why);
            vm.revertToState(snap);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", name, "|", _shapeName(s), reason));
            if (ok) ++reached;
            if (ok && smaller == 0) ++knifeEdges;
        }
        console2.log(string.concat("CENSUS|", name), reached, knifeEdges);
        assertEq(CURVES + 6 - reached, OTHER_LP_SHAPES_UNREACHED, "shapes where the refusal cannot be reached");
        assertEq(knifeEdges, OTHER_LP_KNIFE_EDGES, "edges so sharp that no smaller burn passes either");
        assertGt(reached - knifeEdges, 0, "a smaller burn passes");
    }

    function test_burn_leavingTheCurvePriced_neverRefusedForThePrice_tenCurves() public {
        assertEq(_census(_controlScenario, "burn, control", 6), CURVES + 6, "every shape burns and stays priced");
    }

    function testFuzz_burn_refusedForThePriceOnlyWithALoanOpenOrOutOfRatioWhileAnotherLpStays(uint256 seed) public {
        _controlBurns(_seededShape(seed), seed, 4, (seed >> 240) % 2 == 0);
    }

    function test_burn_noLoan_aliceLeavesOnlyDustWhileBobStays_passes_bobThenExitsWithoutFee() public {
        _openFresh(Shape({ tier: 3000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 }), 10, 10);
        (uint256 bobLp,,) = _mintShare(dina, 1, 1000);
        assertGt(bobLp, 0, "Bob holds a thousandth of the pool");
        (bool ok, uint256 alice0, uint256 alice1,) = _burn(lp, _lpOf(lp));
        assertTrue(ok, "no loan open: Alice's burn passes although it leaves only dust and Bob stays");
        assertEq(alice0, 9_989_999_999_999_990_010, "Alice receives 9.99, her 0.1% burn fee stays in (token0)");
        assertEq(alice1, 9_989_999_999_999_990_010, "Alice receives 9.99, her 0.1% burn fee stays in (token1)");
        (uint256 reserve0, uint256 reserve1) = _p().getReserves();
        assertEq(reserve0, 20_000_000_000_009_990, "0.02 is left (token0)");
        assertEq(reserve1, 20_000_000_000_009_990, "0.02 is left (token1)");
        assertEq(_status(), OUT_OF_BOUNDS, "too little for the curve to give a price");
        (uint256 bob0, uint256 bob1) = _lpLeftBehindExitsWithoutFee(bobLp);
        assertEq(bob0, 19_999_999_999_989_990, "Bob receives 0.02 with Alice's fee (token0)");
        assertEq(bob1, 19_999_999_999_989_990, "Bob receives 0.02 with Alice's fee (token1)");
    }

    function test_burn_noLoan_aBurnLeavingOnlyDustPassesWhileAnotherLpStays_whoStillExitsWithoutFee_tenCurves() public {
        assertEq(
            _census(_dustLeftScenario, "burn, no loan, leaves only dust, another LP stays", 6),
            CURVES + 6,
            "every shape leaves only dust and the LP left behind exits"
        );
    }

    function testFuzz_burn_noLoan_aBurnLeavingOnlyDustPassesWhileAnotherLpStays_whoStillExitsWithoutFee(uint256 seed)
        public
    {
        _dustLeft(_seededShape(seed), _bound(seed >> 16, 1, 20), _bound(seed >> 32, 1, 10));
    }
}

abstract contract HumanSpecPriceabilityGuardsFixture is HumanSpecPriceabilityFixture {
    /// @dev A swap that would take the curve past the edge of its price domain is refused; the largest one that
    /// passes leaves it priced.
    function _swapScenario(Shape memory s) internal returns (bool exercised_) {
        bool side = _sideOf(s);
        _openFresh(s, 1000, 500);
        (bool ok, bytes4 err,) = _swapProbe(side, _reserveIn(side) * 1000);
        assertFalse(ok, "a swap of a thousand times the reserve is refused");
        assertEq(err, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector, "the curve cannot price it");
        assertEq(_status(), PRICED, "the pool keeps its price");
        (bool edged, uint256 edge) = _edgeSwap(side);
        assertTrue(edged, "the largest swap the pair takes lands");
        assertEq(_status(), PRICED, "and leaves the curve priced");
        (ok, err,) = _swapProbe(side, _reserveIn(side) / 100 + 1);
        console2.log("SWAP|largest swap in, reserve in after it, one more swap refused", edge, _reserveIn(side), !ok);
        exercised_ = true;
    }

    /// @dev A fill whose retained fee alone would grow one reserve past the curve's domain is refused; the pool
    /// keeps its price.
    function _feeCommitScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 1000, 500);
        int24 tick = _spotTick();
        uint256 size = 1e12 * _unit(true);
        token0.mint(bob, size);
        (uint256 escrowed,) = _placeAt(bob, true, size, tick, false);
        if (escrowed == 0) {
            why = "the wall did not land";
            return false;
        }
        uint256 reserve1 = _reserve(false);
        (uint256 passedAt, uint256 refusedAt) = _escalateFill(tick, reserve1);
        if (refusedAt == 0) return false;
        assertGt(passedAt, 0, "a smaller fill passes");
        assertEq(_status(), PRICED, "the refused fill leaves the pool priced");
        (bool swapped, bytes4 swapErr,) = _swapProbe(true, refusedAt);
        console2.log(
            "FEE-COMMIT|reserve of the input token, largest fill input that passed, smallest refused",
            reserve1,
            passedAt,
            refusedAt
        );
        console2.log("FEE-COMMIT|the same input as a swap: lands, refusal", swapped, uint256(uint32(swapErr)));
        exercised_ = true;
    }

    function _escalateFill(int24 tick, uint256 reserve1) internal returns (uint256 passedAt_, uint256 refusedAt_) {
        for (uint256 k; k < 10; ++k) {
            uint256 amountIn = reserve1 * 10 ** k;
            (bool ok, bytes4 err, uint8 left) = _fillProbe(true, tick, amountIn);
            if (ok) {
                assertEq(left, PRICED, "a fill that passes leaves the curve priced");
                passedAt_ = amountIn;
                continue;
            }
            if (err != IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector) {
                why = string.concat("the fill was refused by another limit ", vm.toString(abi.encodePacked(err)));
                return (passedAt_, 0);
            }
            return (passedAt_, amountIn);
        }
        why = "no fill of up to 1e9 times the reserve was refused";
    }

    function _sideLoans(bool side) internal view returns (uint256 open_) {
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            if (!_p().getIsLoanActive(theBorrowerLoans[i])) continue;
            if (_p().getLoan(theBorrowerLoans[i]).isToken0 == side) ++open_;
        }
    }

    function _ageUntilWork(bool side) internal returns (LiquidationResult memory r_, bool work_) {
        for (uint256 i; i < 90 && !work_; ++i) {
            uint256 step = _ageStep(side);
            if (step == 0) break;
            _nextBlock(step);
            r_ = _probeLiquidate();
            work_ = (side ? r_.parked0 : r_.parked1) || (side ? r_.liquidatedTicks0 : r_.liquidatedTicks1) != 0;
        }
    }

    function _openForLoans(Shape memory s, bool side) internal returns (bool ok_) {
        _openFresh(s, 100_000, 50_000);
        _widen();
        _setLendFactor(side, 100_000);
        ok_ = _lend(theLender, side, 3 * _reserve(side)) != 0;
        if (!ok_) why = "the lend did not land";
    }

    /// @dev A loan as large as the borrowed side's reserve comes due: settling it would empty that side, so the
    /// liquidation is put on hold and the pool keeps its price. A small loan on the same shape is settled.
    function _parkScenario(Shape memory s) internal returns (bool exercised_) {
        bool side = _sideOf(s);
        uint256 snap = vm.snapshotState();
        if (!_openForLoans(s, side)) return false;
        uint256 reserve = _reserve(side);
        _borrowLadder(side, reserve * 97 / 100, rung);
        if (_borrowed(side) < reserve * 9 / 10) {
            why = "the loans of 97 % of the reserve did not land";
            return false;
        }
        _maxRatesOn(side);
        (bool held, uint256 settled) = _ageUntilHeld(side);
        if (!held) {
            why = "no liquidation was put on hold";
            return false;
        }
        LiquidationResult memory r;
        uint256 prefix;
        for (uint256 call; call < 20; ++call) {
            r = _liquidateNow();
            assertEq(_status(), PRICED, "a walk that holds part of the due loans leaves the curve priced");
            if (side ? r.liquidatedTicks0 == 0 : r.liquidatedTicks1 == 0) break;
            prefix += side ? r.liquidatedTicks0 : r.liquidatedTicks1;
        }
        assertTrue(side ? r.parked0 : r.parked1, "the liquidation that would leave no price is put on hold");
        assertEq(side ? r.liquidatedTicks0 : r.liquidatedTicks1, 0, "the held walk settles nothing more");
        assertEq(_status(), PRICED, "the pool keeps its price");
        assertGt(_sideLoans(side), 0, "the loans stay open");
        _logHold(side);
        console2.log("PARK|ticks settled before the hold, settled by the walks that held the rest", settled, prefix);
        vm.revertToState(snap);
        exercised_ = _smallLoanIsSettled(s, side);
    }

    function _ageUntilHeld(bool side) internal returns (bool held_, uint256 settled_) {
        (LiquidationResult memory probe, bool work) = _ageUntilWork(side);
        for (uint256 round; round < 40 && work && !(side ? probe.parked0 : probe.parked1); ++round) {
            LiquidationResult memory done = _liquidateNow();
            settled_ += side ? done.liquidatedTicks0 : done.liquidatedTicks1;
            assertEq(_status(), PRICED, "every settled liquidation leaves the curve priced");
            (probe, work) = _ageUntilWork(side);
        }
        held_ = side ? probe.parked0 : probe.parked1;
    }

    function _logHold(bool side) internal view {
        (uint256 open, uint256 principal, uint256 collateral) = _activeLoans();
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint8 allAtOnce = side
            ? _classify(r0 > principal ? r0 - principal : 0, r1 + collateral)
            : _classify(r0 + collateral, r1 > principal ? r1 - principal : 0);
        console2.log(
            string.concat("PARK|settling every open loan at once would leave the curve ", _statusName(allAtOnce)),
            open,
            principal,
            side ? r0 : r1
        );
    }

    function _smallLoanIsSettled(Shape memory s, bool side) internal returns (bool settled_) {
        if (!_openForLoans(s, side)) return false;
        delete theBorrowerLoans;
        (bool ok,) = _borrowExact(theBorrower, side, _reserve(side) / 20);
        if (!ok) {
            why = "the small loan did not land";
            return false;
        }
        _maxRatesOn(side);
        (LiquidationResult memory probe, bool work) = _ageUntilWork(side);
        if (!work) {
            why = "the small loan never came due";
            return false;
        }
        assertFalse(side ? probe.parked0 : probe.parked1, "a small loan is never put on hold for the price");
        LiquidationResult memory r = _liquidateNow();
        assertGt(side ? r.liquidatedTicks0 : r.liquidatedTicks1, 0, "the small loan is settled");
        assertEq(_status(), PRICED, "and the pool keeps its price");
        settled_ = true;
    }

    /// @dev A one-sided donation that would leave the curve without a price is refused, the donor keeps his tokens
    /// and the pool its price.
    function _donationScenario(Shape memory s) internal returns (bool exercised_) {
        bool side = _sideOf(s);
        _openFresh(s, 1000, 500);
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint256 amount;
        uint8 wouldBe;
        for (uint256 k = 1; k < 10 && wouldBe == PRICED; ++k) {
            amount = _reserve(side) * 10 ** k;
            wouldBe = side ? _classify(r0 + amount, r1) : _classify(r0, r1 + amount);
        }
        assertTrue(wouldBe != PRICED, "a large enough one-sided donation would leave no price");
        MockERC20Flex token = side ? token0 : token1;
        uint256 before = token.balanceOf(dina);
        (bool ok, bytes4 err) = _donateTry(dina, side, amount);
        assertFalse(ok, "the donation is refused");
        assertEq(err, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, "it moves no price");
        assertEq(token.balanceOf(dina) - before, amount, "the donor keeps his tokens");
        assertEq(_status(), PRICED, "the pool keeps its price");
        console2.log(string.concat("DONATION|refused, it would have left the curve ", _statusName(wouldBe)), amount);
        exercised_ = true;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecPriceabilityGuardsTest is HumanSpecPriceabilityGuardsFixture {
    function test_swap_thatWouldTakeTheCurvePastItsPrice_refused_poolKeepsItsPrice_tenCurves() public {
        assertEq(_census(_swapScenario, "swap past the price", 6), CURVES + 6, "every shape refuses it");
    }

    function test_feeCommit_fillWhoseFeeWouldFreezeTheCurve_refused_poolKeepsItsPrice_tenCurves() public {
        assertEq(_census(_feeCommitScenario, "fee commit", 6), CURVES + 6, "every shape refuses it");
    }

    function test_liquidation_thatWouldLeaveNoPrice_putOnHold_poolKeepsItsPrice_tenCurves() public {
        uint256 reached = _census(_parkScenario, "liquidation on hold", 6);
        assertEq(CURVES + 6 - reached, 5, "shapes where the loans could not be sized or never came due on hold");
    }

    function test_donation_thatWouldLeaveNoPrice_refused_poolKeepsItsPrice_tenCurves() public {
        assertEq(_census(_donationScenario, "donation", 6), CURVES + 6, "every shape refuses it");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecPriceabilityAdminMeasureTest is HumanSpecPriceabilityFixture {
    struct AdminTally {
        uint256 edges;
        uint256 gammaRamps;
        uint256 gammaUnpriced;
        uint256 aRamps;
        uint256 aUnpriced;
        uint256 repegs;
        uint256 repegUnpriced;
        uint256 aged;
        uint256 agedUnpriced;
        uint256 impairedBurns;
        uint256 healed;
    }

    function _afterRamp(uint64 ann, uint64 gamma, string memory what, AdminTally memory t)
        internal
        returns (bool unpriced_)
    {
        factory.rampAGamma(ann, gamma, uint64(vm.getBlockTimestamp() + 1 days), _pairList());
        _nextBlock(12 hours);
        uint8 halfway = _status();
        _nextBlock(12 hours + 1);
        uint8 ended = _status();
        unpriced_ = ended != PRICED;
        (bool burned, bytes4 burnErr,) = _probeBurnLeaves(lp, _lpOf(lp) / 100);
        if (burnErr == IUniPoolPairCore.UniPoolPairImpairedBurn.selector) ++t.impairedBurns;
        console2.log(
            string.concat(
                "ADMIN|", what, "|halfway ", _statusName(halfway), "|ended ", _statusName(ended), "|burn of 1 % "
            ),
            burned,
            uint256(uint32(burnErr))
        );
        if (unpriced_ && _healingSwapLands(what)) ++t.healed;
    }

    function _healingSwapLands(string memory what) internal returns (bool healed_) {
        uint256 drained = _reserveIn(false);
        for (uint256 k; k < 5 && !healed_; ++k) {
            (bool landed, bytes4 err, uint8 left) = _swapProbe(false, drained * 10 ** k / 100 + 1);
            console2.log(
                string.concat(
                    "ADMIN|",
                    what,
                    "|swap of the drained token, percent of its reserve ",
                    vm.toString(10 ** k),
                    landed ? string.concat("|lands, leaves ", _statusName(left)) : "|refused"
                ),
                uint256(uint32(err))
            );
            healed_ = landed && left == PRICED;
        }
    }

    function _measureCurve(uint256 i, AdminTally memory t) internal {
        Shape memory s = _loopShape(i);
        _openFresh(s, 2700, 2700);
        _nextBlock(1 days + 1);
        (bool edged,) = _edgeSwap(true);
        if (!edged || _status() != PRICED) return;
        ++t.edges;
        (uint64 ann, uint64 gamma,,,,) = _p().getCurveParams();
        uint256 snap = vm.snapshotState();
        uint64 gammaUp = uint64(FixedPointMathLib.min(uint256(gamma) * 10, MAX_GAMMA));
        if (gammaUp != gamma) {
            ++t.gammaRamps;
            if (_afterRamp(ann, gammaUp, string.concat("curve ", vm.toString(i), "|gamma x10"), t)) ++t.gammaUnpriced;
            vm.revertToState(snap);
        }
        uint64 annUp = uint64(FixedPointMathLib.min(uint256(ann) * 10, MAX_A));
        if (annUp != ann) {
            ++t.aRamps;
            if (_afterRamp(annUp, gamma, string.concat("curve ", vm.toString(i), "|A x10"), t)) ++t.aUnpriced;
            vm.revertToState(snap);
        }
        factory.setRepegParams(0, 1, 1, _pairList());
        _nextBlock(1 hours);
        bool[] memory committed = factory.forceRepeg(_pairList());
        ++t.repegs;
        if (_status() != PRICED) ++t.repegUnpriced;
        console2.log(
            string.concat(
                "ADMIN|curve ",
                vm.toString(i),
                "|forced repeg after the fastest oracle, commits, leaves ",
                _statusName(_status())
            ),
            committed[0]
        );
        vm.revertToState(snap);
    }

    function _measureAging(uint256 i, AdminTally memory t) internal {
        Shape memory s = _loopShape(i);
        _openSeasoned(s);
        if (!_loansOpen()) return;
        _maxRatesOn(true);
        _maxRatesOn(false);
        for (uint256 year; year < 5; ++year) {
            _nextBlock(365 days);
            _settle();
        }
        ++t.aged;
        if (_status() != PRICED) ++t.agedUnpriced;
        console2.log(
            string.concat(
                "ADMIN|curve ", vm.toString(i), "|five years at the highest rates leave ", _statusName(_status())
            )
        );
    }

    function test_measure_adminRampRepegOrTime_canLeaveAPriceablePoolWithoutAPrice_tenCurves() public {
        AdminTally memory t;
        for (uint256 i; i < CURVES; ++i) {
            uint256 snap = vm.snapshotState();
            _measureCurve(i, t);
            vm.revertToState(snap);
            _measureAging(i, t);
            vm.revertToState(snap);
        }
        console2.log(
            "ADMIN|edges reached, gamma ramps, gamma ramps that left no price", t.edges, t.gammaRamps, t.gammaUnpriced
        );
        console2.log("ADMIN|A ramps, A ramps that left no price", t.aRamps, t.aUnpriced);
        console2.log("ADMIN|forced repegs, repegs that left no price", t.repegs, t.repegUnpriced);
        console2.log("ADMIN|pools aged five years, aged pools left without a price", t.aged, t.agedUnpriced);
        console2.log(
            "ADMIN|burns refused as ImpairedBurn after a ramp, ramps a swap of the drained token healed",
            t.impairedBurns,
            t.healed
        );
    }
}

abstract contract HumanSpecPriceabilityRandomFixture is HumanSpecPriceabilityFixture {
    uint256 internal constant DOOR_SWAP = 0;
    uint256 internal constant DOOR_FILL = 1;
    uint256 internal constant DOOR_PLACE = 2;
    uint256 internal constant DOOR_CANCEL = 3;
    uint256 internal constant DOOR_COLLECT = 4;
    uint256 internal constant DOOR_LEND = 5;
    uint256 internal constant DOOR_UNLEND = 6;
    uint256 internal constant DOOR_BORROW = 7;
    uint256 internal constant DOOR_REPAY = 8;
    uint256 internal constant DOOR_MINT = 9;
    uint256 internal constant DOOR_BURN = 10;
    uint256 internal constant DOOR_LIQUIDATE = 11;
    uint256 internal constant DOOR_DONATE = 12;
    uint256 internal constant DOOR_WAIT = 13;
    uint256 internal constant DOORS = 14;

    uint256[DOORS] internal doorCalls;
    uint256[DOORS] internal doorLanded;
    uint256[DOORS] internal doorRefused;
    uint256[DOORS] internal doorPriceRefused;
    uint256 internal liquidationsOnHold;
    bool internal leftWithoutPrice;
    bool internal unpricedByALoanFreeBurn;
    string internal leftBy;

    function _doorName(uint256 door) internal pure returns (string memory name_) {
        string[DOORS] memory names = [
            "swap",
            "fillTick",
            "placeOrder",
            "cancelOrder",
            "collectOrder",
            "lend",
            "unlend",
            "borrow",
            "repay",
            "mint",
            "burn",
            "liquidate",
            "donate",
            "time passes"
        ];
        name_ = names[door];
    }

    function _openCrowded(Shape memory s) internal {
        _openSeasoned(s);
        _widen();
        _setLendFactor(true, 100_000);
        _setLendFactor(false, 30_000);
        _fund(dina);
        _lend(theLender, true, 3 * _reserve(true));
        _lend(theLender, false, _reserve(false) / 10);
        _placeAt(bob, true, 50 * _unit(true), _orderTick(true, 2), false);
        _placeAt(bob, false, 50 * _unit(false), _orderTick(false, 2), false);
        _borrowLadder(true, _reserve(true) * 9 / 10, rung);
        _borrowUpTo(false, _cap(false) / 3);
        _maxRatesOn(true);
        _maxRatesOn(false);
        assertEq(_status(), PRICED, "a priceable start");
    }

    function _liveOrder(uint256 seed) internal view returns (bool found_, uint256 id_, Order memory o_) {
        if (bobOrders.length == 0) return (false, 0, o_);
        id_ = bobOrders[seed % bobOrders.length];
        o_ = OrderBook.getOrder(IUniPoolPairViews(address(pair)), id_);
        found_ = o_.owner != address(0);
    }

    function _mintTry(address who, uint256 numerator, uint256 denominator) internal returns (bool ok_, bytes4 err_) {
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        uint256 amount0 = basis0 * numerator / denominator;
        uint256 amount1 = basis1 * numerator / denominator;
        if (amount0 == 0 || amount1 == 0 || amount0 > type(uint128).max || amount1 > type(uint128).max) {
            return (false, bytes4(0));
        }
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.mint(uint128(amount0), uint128(amount1), who, "") {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _collectTry(uint256 id) internal returns (bool ok_, bytes4 err_) {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.startPrank(bob);
        try pair.collectOrder(id, address(0), batch) returns (uint256, uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _swapDoor(uint256 seed, bool side, bool big) internal returns (bool ok_, bytes4 err_, bool price_) {
        uint256 reserveIn = _reserveIn(side);
        uint256 amount =
            big ? reserveIn * _bound(seed >> 16, 1, 2000) / 10 : reserveIn * _bound(seed >> 16, 1, 1000) / 10_000 + 1;
        (ok_, err_) = _swapTry(side, amount);
        price_ = err_ == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
            || err_ == IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector;
    }

    function _fillDoor(uint256 seed, bool big) internal returns (bool ok_, bytes4 err_, bool price_) {
        (bool found,, Order memory o) = _liveOrder(seed >> 24);
        if (!found) return (false, bytes4(0), false);
        uint256 reserveIn = _reserveIn(o.inputIsToken0);
        uint256 amount =
            big ? reserveIn * _bound(seed >> 40, 1, 100_000) : reserveIn * _bound(seed >> 40, 1, 100) / 1000 + 1;
        (ok_, err_) = _fillTry(o.inputIsToken0, o.tick, amount);
        price_ = err_ == IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector;
    }

    function _placeDoor(uint256 seed, bool side, bool big) internal returns (bool ok_, bytes4 err_) {
        uint256 size = big ? _reserve(side) * _bound(seed >> 16, 1, 1000) : _unit(side) * _bound(seed >> 16, 1, 1000);
        (side ? token0 : token1).mint(bob, size);
        int24 tick = _orderTick(side, (seed >> 32) % 6);
        bool lent = (seed >> 40) % 2 == 0;
        if (lent) size = FixedPointMathLib.min(size, _availableLentOrder(tick, side));
        uint256 escrowed;
        (escrowed, err_) = _placeAt(bob, side, size, tick, lent);
        ok_ = escrowed != 0;
    }

    function _borrowDoor(uint256 seed, bool side, bool big) internal returns (bool ok_, bytes4 err_) {
        uint256 wanted = big ? _reserve(side) : _reserve(side) * _bound(seed >> 16, 1, 100) / 1000 + 1;
        (bool found, BorrowParams memory params) = _loanWithRoom(theBorrower, side, wanted);
        if (!found) return (false, bytes4(0));
        vm.startPrank(theBorrower);
        try pair.borrow(params) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            theBorrowerLoans.push(id);
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _burnDoor(uint256 seed, bool big) internal returns (bool ok_, bytes4 err_, bool price_) {
        uint256 pick = (seed >> 16) % 3;
        address who = pick == 0 ? lp : pick == 1 ? lp2 : dina;
        uint256 held = _lpOf(who);
        if (held == 0) return (false, bytes4(0), false);
        uint256 amount = big ? held - (held >> _bound(seed >> 24, 0, 30)) : _bound(seed >> 24, 1, held);
        if (amount == 0) amount = held;
        (ok_,,, err_) = _burn(who, amount);
        price_ = err_ == IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector
            || err_ == IUniPoolPairCore.UniPoolPairImpairedBurn.selector;
    }

    function _donateDoor(uint256 seed, bool side, bool big) internal returns (bool ok_, bytes4 err_, bool price_) {
        uint256 amount = big
            ? _reserve(side) * _bound(seed >> 16, 1, 1000)
            : _reserve(side) * _bound(seed >> 16, 1, 100) / 10_000 + 1;
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint8 wouldBe = side ? _classify(r0 + amount, r1) : _classify(r0, r1 + amount);
        (ok_, err_) = _donateTry(dina, side, amount);
        price_ = err_ == IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector && wouldBe != PRICED;
    }

    function _liquidateDoor(uint256 seed) internal returns (bool ok_, bytes4 err_, bool price_) {
        vm.prank(stranger);
        try pair.liquidate(_bound(seed >> 16, 1, 1000)) returns (LiquidationResult memory r) {
            ok_ = true;
            if ((r.parked0 || r.parked1) && r.liquidatedTicks0 + r.liquidatedTicks1 == 0) ++liquidationsOnHold;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        price_ = err_ == IUniPoolPairCore.UniPoolPairLiquidationUnpriceable.selector;
    }

    function _door(uint256 door, uint256 seed) internal returns (bool ok_, bytes4 err_, bool price_) {
        bool side = (seed >> 8) % 2 == 0;
        bool big = (seed >> 9) % 2 == 0;
        if (door == DOOR_SWAP) {
            (ok_, err_, price_) = _swapDoor(seed, side, big);
        } else if (door == DOOR_FILL) {
            (ok_, err_, price_) = _fillDoor(seed, big);
        } else if (door == DOOR_PLACE) {
            (ok_, err_) = _placeDoor(seed, side, big);
        } else if (door == DOOR_CANCEL || door == DOOR_COLLECT) {
            (bool found, uint256 id,) = _liveOrder(seed >> 24);
            if (!found) return (false, bytes4(0), false);
            if (door == DOOR_CANCEL) (ok_,, err_) = _cancel(bob, id, 0, big);
            else (ok_, err_) = _collectTry(id);
        } else if (door == DOOR_LEND) {
            ok_ = _lend(theLender, side, big ? _reserve(side) : _reserve(side) / 100 + 1) != 0;
        } else if (door == DOOR_UNLEND) {
            (,, uint256 value) = _p().getSupplyPosition(theLender, side);
            (ok_, err_) = _unlendAssets(theLender, side, big ? value : value / 4 + 1);
        } else if (door == DOOR_BORROW) {
            (ok_, err_) = _borrowDoor(seed, side, big);
        } else if (door == DOOR_REPAY) {
            if (theBorrowerLoans.length == 0) return (false, bytes4(0), false);
            LoanId id = theBorrowerLoans[(seed >> 16) % theBorrowerLoans.length];
            if (!_p().getIsLoanActive(id)) return (false, bytes4(0), false);
            (ok_,, err_) = _repayLoan(theBorrower, id);
        } else if (door == DOOR_MINT) {
            (ok_, err_) = _mintTry((seed >> 16) % 2 == 0 ? lp2 : dina, _bound(seed >> 24, 1, big ? 4000 : 40), 100);
        } else if (door == DOOR_BURN) {
            (ok_, err_, price_) = _burnDoor(seed, big);
        } else if (door == DOOR_LIQUIDATE) {
            (ok_, err_, price_) = _liquidateDoor(seed);
        } else if (door == DOOR_DONATE) {
            (ok_, err_, price_) = _donateDoor(seed, side, big);
        } else {
            _nextBlock(_bound(seed >> 16, 1 hours, 30 days));
            vm.prank(stranger);
            try pair.stabilize() {
                ok_ = true;
            } catch (bytes memory reason) {
                err_ = bytes4(reason);
            }
        }
    }

    function _randomAct(uint256 seed) internal {
        uint256 door = seed % DOORS;
        ++doorCalls[door];
        bool pricedBefore = _status() == PRICED;
        (bool ok,, bool price) = _door(door, seed);
        if (ok) {
            ++doorLanded[door];
        } else {
            ++doorRefused[door];
            if (price) ++doorPriceRefused[door];
        }
        if (_status() == PRICED) {
            unpricedByALoanFreeBurn = false;
        } else if (pricedBefore && _loanFreeBurnLeftDustOrTheLockAlone(door)) {
            unpricedByALoanFreeBurn = true;
        } else if (pricedBefore && !leftWithoutPrice) {
            leftWithoutPrice = true;
            leftBy = _doorName(door);
        }
    }

    function _loanFreeBurnLeftDustOrTheLockAlone(uint256 door) internal view returns (bool left_) {
        left_ = door == DOOR_BURN && !_loansOpen()
            && (_status() == OUT_OF_BOUNDS || _p().getLPSupply() == _p().getLockedLiquidity());
    }

    function _totals() internal view returns (uint256 calls_, uint256 landed_, uint256 priceRefused_) {
        for (uint256 d; d < DOORS; ++d) {
            calls_ += doorCalls[d];
            landed_ += doorLanded[d];
            priceRefused_ += doorPriceRefused[d];
        }
    }

    function _logDoors(string memory what) internal view {
        for (uint256 d; d < DOORS; ++d) {
            console2.log(
                string.concat(
                    "RANDOM|",
                    what,
                    "|",
                    _doorName(d),
                    "|calls ",
                    vm.toString(doorCalls[d]),
                    "|landed ",
                    vm.toString(doorLanded[d]),
                    "|refused ",
                    vm.toString(doorRefused[d]),
                    "|refused for the price ",
                    vm.toString(doorPriceRefused[d])
                )
            );
        }
        (uint256 calls, uint256 landed, uint256 priceRefused) = _totals();
        console2.log(
            string.concat("RANDOM|", what, "|calls, landed, refused for the price, liquidations on hold"),
            calls,
            landed,
            priceRefused
        );
        console2.log(string.concat("RANDOM|", what, "|liquidations on hold"), liquidationsOnHold);
    }

    function _resetDoors() internal {
        for (uint256 d; d < DOORS; ++d) {
            (doorCalls[d], doorLanded[d], doorRefused[d], doorPriceRefused[d]) = (0, 0, 0, 0);
        }
        liquidationsOnHold = 0;
        leftWithoutPrice = false;
        unpricedByALoanFreeBurn = false;
        leftBy = "";
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecPriceabilityRandomTest is HumanSpecPriceabilityRandomFixture {
    function _invariantLikeShape(uint256 i) internal pure returns (Shape memory s_) {
        uint256[3] memory curves = [uint256(0), 4, 9];
        uint8[2][3] memory decimals = [[18, 6], [6, 18], [18, 18]];
        s_ = Shape({
            tier: 10_000,
            curve: curves[i % 3],
            fee: uint8(i % 4),
            decimals0: decimals[i % 3][0],
            decimals1: decimals[i % 3][1]
        });
    }

    function test_priceability_anySequenceOfActions_poolKeepsItsPrice_threeCurvesEveryFee() public {
        uint256 allPriceRefused;
        for (uint256 i; i < 6; ++i) {
            uint256 snap = vm.snapshotState();
            _resetDoors();
            Shape memory s = _invariantLikeShape(i);
            _openCrowded(s);
            for (uint256 k; k < 80; ++k) {
                _randomAct(uint256(keccak256(abi.encode("human spec priceability", i, k))));
                assertFalse(leftWithoutPrice, string.concat("an action left the pool without a price: ", leftBy));
            }
            (, uint256 landed, uint256 priceRefused) = _totals();
            _logDoors(_shapeName(s));
            assertGt(landed, 0, "actions land");
            allPriceRefused += priceRefused;
            vm.revertToState(snap);
        }
        assertGt(allPriceRefused, 0, "the price rule refused some actions: the sequences reach the edge");
    }
}

contract HumanSpecPriceabilityHandler {
    HumanSpecPriceabilityInvariantBase internal immutable SUITE;

    constructor(HumanSpecPriceabilityInvariantBase suite) {
        SUITE = suite;
    }

    function act(uint256 seed) external {
        (bool ok, bytes memory err) = address(SUITE).call(abi.encodeCall(SUITE.actAny, (seed)));
        if (!ok && err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract HumanSpecPriceabilityInvariantBase is HumanSpecPriceabilityRandomFixture {
    HumanSpecPriceabilityHandler internal handler;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public virtual override {
        super.setUp();
        _openCrowded(_invariantShape());
        handler = new HumanSpecPriceabilityHandler(this);
        targetContract(address(handler));
    }

    function actAny(uint256 seed) external {
        _randomAct(seed);
    }

    function afterInvariant() public {
        _logDoors("invariant");
        (, uint256 landed,) = _totals();
        if (landed == 0) {
            assertTrue(_aUserDoorLands(), "actions land: the invariant does not pass by refusing everything");
        }
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_noActionLeavesThePoolWithoutAPrice() public view {
        assertFalse(leftWithoutPrice, string.concat("an action left the pool without a price: ", leftBy));
        if (!unpricedByALoanFreeBurn) assertEq(_status(), PRICED, "the committed curve has a price");
    }

    function _replayActs(uint256[] memory seeds) internal {
        for (uint256 i; i < seeds.length; ++i) {
            handler.act(seeds[i]);
        }
        invariant_noActionLeavesThePoolWithoutAPrice();
        assertFalse(_loansOpen(), "no loan is open");
        assertEq(_p().getLPSupply(), _p().getLockedLiquidity(), "the last LP took everything back");
        assertEq(_status(), OUT_OF_BOUNDS, "the lock alone is too little for the curve to give a price");
    }

    function _aUserDoorLands() internal returns (bool lands_) {
        for (uint256 k; k < 4 && !lands_; ++k) {
            uint256 base = uint256(keccak256(abi.encode("human spec priceability vacuity", k))) / DOORS * DOORS;
            for (uint256 door; door < DOORS && !lands_; ++door) {
                if (door == DOOR_LIQUIDATE || door == DOOR_WAIT) continue;
                uint256 snap = vm.snapshotState();
                handler.act(base + door);
                (, uint256 landed,) = _totals();
                lands_ = landed != 0;
                vm.revertToStateAndDelete(snap);
            }
        }
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecPriceabilityInvariantFlattestCurveModel is HumanSpecPriceabilityInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 6 });
    }

    function test_burn_lastLpLeavesLoanFree_onlyTheLockStaysWithoutAPrice_noActionBlamed() public {
        uint256[] memory seeds = new uint256[](4);
        seeds[0] = 58_918_344_489_833_099_189;
        seeds[1] = 767_238_400_306_810_488_970_006_894_026_706_003;
        seeds[2] = 164;
        seeds[3] = 1_005_000_000_000_000_000;
        _replayActs(seeds);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecPriceabilityInvariantDefaultCurveModel is HumanSpecPriceabilityInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: UTILIZATION_FEE, decimals0: 18, decimals1: 18 });
    }

    function test_burn_lastLpLeavesLoanFree_onlyTheLockStaysWithoutAPrice_noActionBlamed() public {
        uint256[] memory seeds = new uint256[](5);
        seeds[0] = 58_918_344_489_833_099_189;
        seeds[1] =
        102_214_289_364_783_812_720_486_226_270_237_514_128_824_620_795_764_380_148_087_716_096_398_147_452_929;
        seeds[2] = 164;
        seeds[3] = 293;
        seeds[4] = 1_005_000_000_000_000_000;
        _replayActs(seeds);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecPriceabilityInvariantSteepestCurveModel is HumanSpecPriceabilityInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }

    function _oneCallOverTheRun(uint256 repeated, uint256 mixedAt, uint256 mixedIn, uint256 last)
        internal
        pure
        returns (uint256[] memory seeds_)
    {
        seeds_ = new uint256[](24);
        for (uint256 i; i < 24; ++i) {
            seeds_[i] = repeated;
        }
        seeds_[mixedAt] = mixedIn;
        seeds_[23] = last;
    }

    function _replayARunThatLandsNothing(uint256[] memory seeds) internal {
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint256 supply = _p().getLPSupply();
        for (uint256 i; i < seeds.length; ++i) {
            handler.act(seeds[i]);
        }
        (uint256 calls, uint256 landed,) = _totals();
        assertEq(calls, 24, "every call of the run reached its door");
        assertEq(landed, 0, "no action of the run landed");
        (uint256 a0, uint256 a1) = _p().getReserves();
        assertEq(a0, r0, "the run left reserve0 where setUp left it");
        assertEq(a1, r1, "the run left reserve1 where setUp left it");
        assertEq(_p().getLPSupply(), supply, "the run left the LP supply where setUp left it");
        invariant_noActionLeavesThePoolWithoutAPrice();
    }

    function test_burn_lastLpLeavesLoanFree_onlyTheLockStaysWithoutAPrice_noActionBlamed() public {
        uint256[] memory seeds = new uint256[](2);
        seeds[0] = 7304;
        seeds[1] = 4_000_000_000_000_000_000_000;
        _replayActs(seeds);
    }

    function test_afterInvariant_aLentOrderWithoutRoomOverTheRun_landsNothing_aUserDoorStillLands_passes() public {
        _replayARunThatLandsNothing(
            _oneCallOverTheRun(
                237_699_109_412_916_609_236_517_752_930_646,
                6,
                102_699_686_377_792_056_797_372_426_564_423_302_478,
                23_836
            )
        );
        afterInvariant();
    }

    function test_afterInvariant_anUnneededDonationOverTheRun_landsNothing_aUserDoorStillLands_passes() public {
        _replayARunThatLandsNothing(
            _oneCallOverTheRun(
                2_602_518_536_450_296_502_425_468_811_516_984_013_590_081_203_555_925_486_704_467_514,
                3,
                13_886_970_524_721_996_911_304,
                138_222_740_832_516_410_499_381_435_925_610_584_204_961_076_587_922_149_295
            )
        );
        afterInvariant();
    }

    function test_afterInvariant_aPausedPair_landsNothing_noUserDoorLands_fails() public {
        _pause(type(uint64).max);
        for (uint256 i; i < 24; ++i) {
            handler.act(uint256(keccak256(abi.encode("human spec priceability paused pair", i))));
        }
        (uint256 calls, uint256 landed,) = _totals();
        assertEq(calls, 24, "every call of the run reached its door");
        assertEq(landed, 0, "no action of the run landed");
        vm.expectRevert(
            abi.encodeWithSignature(
                "CheatcodeError(string)", "actions land: the invariant does not pass by refusing everything"
            )
        );
        this.afterInvariant();
    }
}
