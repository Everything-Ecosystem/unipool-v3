// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { BorrowParams, LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { UniPoolPairRepegOncePerBlockFixture } from "./UniPoolPairRepegOncePerBlock.t.sol";

abstract contract UniPoolPairRepegSpentStepFixture is UniPoolPairRepegOncePerBlockFixture {
    uint8 internal constant MINT = 3;
    uint8 internal constant BURN = 4;
    uint8 internal constant BORROW = 5;
    uint8 internal constant ORDER = 6;
    uint8 internal constant UPDATE = 7;
    uint8 internal constant SETTLE = 8;
    uint8 internal constant LIQUIDATE = 9;
    uint8 internal constant KINDS = 10;
    uint8 internal constant HONEST = 0;
    uint8 internal constant PUSHES = 1;
    uint8 internal constant LADDER = 2;
    uint256 internal constant BLOCK_TIME = 12;
    uint256 internal constant TREND_BLOCKS = 60;
    uint256 internal constant TREND_BPS = 500;
    uint256 internal constant CATCH_UP_BLOCKS = 30;
    uint24 internal constant MARKET_LP_FEE = 500;
    uint24 internal constant LADDER_TIER = 100;
    uint256 internal constant LADDER_BLOCKS = 10;

    address internal arbitrageur = address(0xA4B2);
    address internal trader = address(0x7AD3);
    LoanId[] internal ladder;
    uint256[] internal ladderCollateral;

    struct Step {
        bool ok;
        uint256 out;
        uint256 steps;
        uint256 refreshes;
    }

    struct Delay {
        uint256 cases;
        uint256 laterSwaps;
        uint256 laterDonations;
        uint256 recovered;
    }

    struct Spend {
        bool ok;
        bool advanced;
        bool dated;
        uint256 steps;
        uint256 stepsAfter;
        bool takenAfter;
    }

    struct Trend {
        bool up;
        uint8 mode;
        uint256 spot0;
        uint256 target;
        uint256 steps;
        uint256 held;
        uint256 liquidated;
        uint256 refused;
        uint256 wayBackStepped;
        uint256 roundTripsHeld;
        uint256 refusedLeftOpen;
        uint256 attackerPaid;
        uint256 attackerReceived;
        uint256 nextLoan;
        uint256 wealth;
        uint256 lastPush0;
        uint256 lastPush1;
    }

    function _xcpProfit() internal view returns (uint256 xcpProfit_) {
        (,,, xcpProfit_,) = _p().getOracleState();
    }

    function _debt(bool isToken0) internal view returns (uint256 debt_) {
        debt_ = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _swapSteps(address who, bool isToken0Out, uint256 amountIn) internal returns (Step memory s_) {
        vm.recordLogs();
        (s_.ok, s_.out) = _swapAs(who, isToken0Out, amountIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        s_.steps = _countOf(logs, IUniPoolPairCore.RepegCommitted.selector);
        s_.refreshes = _countOf(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector);
    }

    function _tinySwap(bool isToken0Out) internal returns (Step memory s_) {
        s_ = _swapSteps(taker, isToken0Out, _reserveIn(isToken0Out) / 10_000);
    }

    function _forcedScale() internal returns (bool forced_, uint256 scale_) {
        uint256 snap = vm.snapshotState();
        forced_ = factory.forceRepeg(_pairList())[0];
        scale_ = _scale();
        vm.revertToStateAndDelete(snap);
    }

    function _stepTakenInItsBlock(string memory what) internal returns (bool stepped_) {
        (bool forced, uint256 forcedScale) = _forcedScale();
        stepped_ = _previewedStepCommits(what);
        if (!stepped_) return false;
        assertTrue(forced, string.concat(what, ": the gate-free step exists"));
        assertEq(_scale(), forcedScale, string.concat(what, ": where the gate-free step lands"));
        _assertNoSecondStep(what);
    }

    function _gateRefusesNextSecond() internal returns (bool refused_) {
        uint256 snap = vm.snapshotState();
        _nextBlock(1);
        Step memory s = _tinySwap(true);
        refused_ = s.ok && s.steps == 0;
        vm.revertToStateAndDelete(snap);
    }

    function _profitBufferAtTheGatesEdge() internal returns (bool refused_) {
        (uint64 buffer, uint64 adjustmentStep, uint64 maTime) = _p().getRepegParams();
        uint256 lo = buffer;
        uint256 hi = 1e18 - 1;
        if (_gateRefusesNextSecond()) return true;
        factory.setRepegParams(uint64(hi), adjustmentStep, maTime, _pairList());
        if (!_gateRefusesNextSecond()) return false;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            factory.setRepegParams(uint64(mid), adjustmentStep, maTime, _pairList());
            if (_gateRefusesNextSecond()) hi = mid;
            else lo = mid;
        }
        factory.setRepegParams(uint64(hi), adjustmentStep, maTime, _pairList());
        refused_ = true;
    }

    function _swapThatStepsFirst() internal returns (bool found_, bool isToken0Out_, uint256 amountIn_) {
        for (uint256 d; d < 2; ++d) {
            bool isToken0Out = d == 0;
            uint256 cap = _reserveIn(isToken0Out) / 2;
            for (uint256 amountIn = _reserveIn(isToken0Out) / 1000; amountIn <= cap; amountIn *= 2) {
                uint256 snap = vm.snapshotState();
                bool stepped = _swapSteps(taker, isToken0Out, amountIn).steps == 1;
                vm.revertToStateAndDelete(snap);
                if (stepped) return (true, isToken0Out, amountIn);
            }
        }
    }

    function _refusedFirstCall(Delay memory t, Shape memory s, bool isToken0Out) internal {
        uint256 snap = vm.snapshotState();
        string memory what = _label(s, isToken0Out, "first swap refused by the profit gate");
        if (_drift(isToken0Out) && _profitBufferAtTheGatesEdge()) {
            _nextBlock(1);
            Preview memory v = _preview();
            if (v.available && !v.gatePassed) _refusedThenTaken(t, v, what);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _refusedThenTaken(Delay memory t, Preview memory v, string memory what) internal {
        ++t.cases;
        uint256 scaleBefore = _scale();
        (bool later, bool laterIsToken0Out, uint256 laterIn) = _swapThatStepsFirst();
        assertTrue(
            later || v.need0 < type(uint128).max || v.need1 < type(uint128).max,
            string.concat(what, ": a later call of the block passes the gate")
        );
        Step memory first = _tinySwap(true);
        assertTrue(first.ok, string.concat(what, ": the first swap goes through"));
        assertEq(first.steps, 0, string.concat(what, ": the first swap takes no step"));
        assertEq(_oracleStamp(), vm.getBlockTimestamp(), string.concat(what, ": and advanced the oracle"));
        assertLt(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": the refused swap leaves the step open"));
        assertEq(_scale(), scaleBefore, string.concat(what, ": the scale holds"));
        _check(what);
        if (later) {
            uint256 snap = vm.snapshotState();
            Step memory l = _swapSteps(taker, laterIsToken0Out, laterIn);
            assertTrue(l.ok, string.concat(what, ": the later swap goes through"));
            assertEq(l.steps, 1, string.concat(what, ": the later swap that passes the gate takes the block's step"));
            assertEq(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": and stamps its date"));
            _check(string.concat(what, ", later swap"));
            _assertNoSecondStep(string.concat(what, ", later swap"));
            ++t.laterSwaps;
            vm.revertToStateAndDelete(snap);
        }
        bool donated = _stepTakenInItsBlock(string.concat(what, ", previewed donation"));
        if (donated) ++t.laterDonations;
        if (later || donated) ++t.recovered;
    }

    function _refusalsOn(uint256 fromCurve, uint256 toCurve) internal returns (Delay memory t_) {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shape(curve);
            _openEveryStep(s);
            _refusedFirstCall(t_, s, true);
            _refusedFirstCall(t_, s, false);
            vm.revertToStateAndDelete(root);
        }
    }

    function _assertDelays(Delay memory t, uint256 atLeast) internal pure {
        assertGe(t.cases, atLeast, "cases reached");
        assertEq(t.recovered, t.cases, "a later call of the same block took the step in every case");
    }

    function _assertRefusals(Delay memory t, uint256 atLeast) internal pure {
        _assertDelays(t, atLeast);
        assertEq(t.laterSwaps, t.cases, "the later swap that passes the gate took the step in every case");
        assertEq(t.laterDonations, t.cases, "the previewed donation took the step in every case");
    }

    function _dueLiquidationOn(bool loanIsToken0) internal returns (bool due_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        if (!_tryBorrowTight(loanIsToken0, uint128((loanIsToken0 ? r0 : r1) * 3 / 100), 2)) return false;
        if (!_otherSwap(uint128(_reserveIn(loanIsToken0) / 4), loanIsToken0)) return false;
        _nextBlock(600);
        uint256 snap = vm.snapshotState();
        uint256 debt = _debt(loanIsToken0);
        pair.stabilize();
        due_ = _debt(loanIsToken0) < debt;
        vm.revertToStateAndDelete(snap);
    }

    function _liquidationThenStep(Delay memory t, bool loanIsToken0, bool viaItsOwnPreamble, string memory what)
        internal
    {
        uint256 snap = vm.snapshotState();
        ++t.cases;
        Preview memory before = _preview();
        uint256 debt = _debt(loanIsToken0);
        uint256 scaleBefore = _scale();
        bool stepped;
        if (viaItsOwnPreamble) {
            Step memory swap = _tinySwap(!loanIsToken0);
            assertTrue(swap.ok, string.concat(what, ": the swap goes through"));
            assertGt(swap.refreshes, 0, string.concat(what, ": its preamble liquidated"));
            assertLe(swap.steps, 1, string.concat(what, ": and steps at most once"));
            if (swap.steps == 1) {
                assertEq(_scale(), before.candidate, string.concat(what, ": the swap takes the previewed step"));
                assertEq(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": and stamps its date"));
                _assertNoSecondStep(what);
                stepped = true;
            }
        } else {
            vm.recordLogs();
            pair.stabilize();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(_countOf(logs, IUniPoolPairCore.RepegCommitted.selector), 0, what);
            assertEq(_countOf(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector), 1, what);
            assertEq(
                _oracleStamp(), vm.getBlockTimestamp(), string.concat(what, ": the liquidation advanced the oracle")
            );
            assertLt(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": and left the block's step open"));
            assertEq(_scale(), scaleBefore, string.concat(what, ": the liquidation takes no step"));
            assertEq(_preview().candidate, before.candidate, string.concat(what, ": the step the preview named"));
        }
        assertLt(_debt(loanIsToken0), debt, string.concat(what, ": the tight loan was liquidated"));
        _check(what);
        if (!stepped) stepped = _stepTakenInItsBlock(what);
        if (stepped) ++t.recovered;
        vm.revertToStateAndDelete(snap);
    }

    function _liquidationDelaysOn(uint256 fromCurve, uint256 toCurve) internal returns (Delay memory t_) {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            for (uint256 side; side < 2; ++side) {
                uint256 root = vm.snapshotState();
                Shape memory s = _shape(curve);
                _openEveryStep(s);
                bool loanIsToken0 = side == 0;
                string memory what = string.concat(_shapeName(s), loanIsToken0 ? ", token0 loan" : ", token1 loan");
                if (_dueLiquidationOn(loanIsToken0)) {
                    _liquidationThenStep(t_, loanIsToken0, false, string.concat(what, ", liquidate then step"));
                    _liquidationThenStep(t_, loanIsToken0, true, string.concat(what, ", the swap liquidates"));
                }
                vm.revertToStateAndDelete(root);
            }
        }
    }

    function _mintAs(address who) internal returns (bool ok_, uint256 liquidity_) {
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        token0.mint(who, basis0 / 100);
        token1.mint(who, basis1 / 100);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.mint(uint128(basis0 / 100), uint128(basis1 / 100), who, "") returns (uint256 liquidity) {
            (ok_, liquidity_) = (true, liquidity);
        } catch { }
        vm.stopPrank();
    }

    function _burnAs(address who) internal returns (bool ok_) {
        (bool minted, uint256 liquidity) = _mintAs(who);
        if (!minted) return false;
        vm.prank(who);
        try pair.burn(liquidity / 2, who) {
            ok_ = true;
        } catch { }
    }

    function _act(uint8 kind, bool isToken0Out) internal returns (bool ok_) {
        if (kind == SWAP) {
            (ok_,) = _swapAs(taker, isToken0Out, _reserveIn(isToken0Out) / 10_000);
        } else if (kind == FILL) {
            ok_ = _fillWall(wallsSellToken0, wallTicks[1], uint128(_unit(!wallsSellToken0) * 1000));
        } else if (kind == DONATE) {
            (bool found, uint256 amount0, uint256 amount1) = _fundingDonation();
            if (found) (ok_,) = _donate(amount0, amount1);
        } else if (kind == MINT) {
            (ok_,) = _mintAs(donor);
        } else if (kind == BURN) {
            ok_ = _burnAs(donor);
        } else if (kind == BORROW) {
            ok_ = _tryBorrowTight(isToken0Out, uint128(_reserveIn(!isToken0Out) / 1000), 4);
        } else if (kind == ORDER) {
            int24 tick = isToken0Out ? _spotTick() - 5 : _spotTick() + 6;
            ok_ = _place(maker, isToken0Out, uint128(_unit(isToken0Out) * 100), tick, false) != 0;
        } else if (kind == UPDATE) {
            pair.updateState();
            ok_ = true;
        } else if (kind == SETTLE) {
            pair.stabilize();
            ok_ = true;
        } else {
            pair.liquidate();
            ok_ = true;
        }
    }

    function _spend(uint8 kind, bool isToken0Out, string memory what) internal returns (Spend memory s_) {
        uint256 snap = vm.snapshotState();
        uint64 stampBefore = _oracleStamp();
        vm.recordLogs();
        s_.ok = _act(kind, isToken0Out);
        s_.steps = _countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector);
        s_.advanced = stampBefore != vm.getBlockTimestamp() && _oracleStamp() == vm.getBlockTimestamp();
        s_.dated = _lastStep() == vm.getBlockTimestamp();
        uint256 inner = vm.snapshotState();
        s_.stepsAfter = _tinySwap(isToken0Out).steps;
        vm.revertToStateAndDelete(inner);
        if (s_.steps == 0) s_.takenAfter = _stepTakenInItsBlock(string.concat(what, ", then the previewed step"));
        _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _kindLabel(uint8 kind) internal pure returns (string memory name_) {
        string[KINDS] memory names = [
            "swap",
            "fillTick",
            "repegDonate",
            "mint",
            "burn",
            "borrow",
            "placeOrder",
            "updateState",
            "stabilize",
            "liquidate"
        ];
        name_ = names[kind];
    }

    function _onlyAStepSpendsTheBlocksStep(Shape memory s, bool isToken0Out) internal returns (uint256 n_) {
        for (uint8 kind; kind < KINDS; ++kind) {
            string memory what = _label(s, isToken0Out, string.concat(_kindLabel(kind), " first in the block"));
            Spend memory x = _spend(kind, isToken0Out, what);
            if (!x.ok && (kind == BORROW || kind == ORDER)) continue;
            assertTrue(x.ok, string.concat(what, ": goes through"));
            bool trades = kind == SWAP || kind == FILL || kind == DONATE;
            assertEq(x.advanced, trades, string.concat(what, ": advances the oracle iff it trades or donates"));
            assertEq(x.steps, trades ? 1 : 0, string.concat(what, ": takes the open step iff it trades or donates"));
            assertEq(x.dated, x.steps == 1, string.concat(what, ": stamps the step's date iff it stepped"));
            assertEq(
                x.stepsAfter, trades ? 0 : 1, string.concat(what, ": the next swap of the block steps iff it did not")
            );
            if (!trades) assertTrue(x.takenAfter, string.concat(what, ": the previewed step commits after it"));
            ++n_;
        }
    }

    function _dueLiquidationsLeaveTheStepOpen(Shape memory s, bool loanIsToken0) internal returns (uint256 n_) {
        uint8[2] memory kinds = [SETTLE, LIQUIDATE];
        for (uint256 i; i < 2; ++i) {
            string memory what = string.concat(
                _shapeName(s), loanIsToken0 ? ", token0 loan due, " : ", token1 loan due, ", _kindLabel(kinds[i])
            );
            Spend memory x = _spend(kinds[i], !loanIsToken0, what);
            assertTrue(x.ok && x.advanced, string.concat(what, ": the liquidation advances the oracle"));
            assertEq(x.steps, 0, string.concat(what, ": and takes no step"));
            assertFalse(x.dated, string.concat(what, ": nor stamps the step's date"));
            assertTrue(x.takenAfter, string.concat(what, ": the previewed step commits after it in its block"));
            ++n_;
        }
    }

    function _spendersOn(uint256 fromCurve, uint256 toCurve) internal returns (uint256 open_, uint256 liquidated_) {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shape(curve);
            _openEveryStep(s);
            for (uint256 d; d < 2; ++d) {
                uint256 snap = vm.snapshotState();
                if (_drift(d == 0)) open_ += _onlyAStepSpendsTheBlocksStep(s, d == 0);
                vm.revertToState(snap);
                if (_dueLiquidationOn(d == 0)) liquidated_ += _dueLiquidationsLeaveTheStepOpen(s, d == 0);
                vm.revertToStateAndDelete(snap);
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _openMarketPool(Shape memory s) internal {
        _openShape(s);
        (, uint16 kink) = _p().getUtilizationFee();
        (,, uint24 burn) = _p().getFeesPips();
        factory.setDynamicFee(0, 0, _pairList());
        factory.setUtilizationFee(0, kink, _pairList());
        factory.setFees(MARKET_LP_FEE, 0, burn, 0, 0, 0, 0, _pairList());
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
    }

    function _valueOf(bool isToken0, uint256 amount, uint256 market) internal pure returns (uint256 value_) {
        value_ = isToken0 ? amount : amount * market / 1e18;
    }

    function _marketAt(Trend memory r, uint256 b) internal pure returns (uint256 market_) {
        if (b >= TREND_BLOCKS) return r.target;
        market_ = r.up
            ? r.spot0 + (r.target - r.spot0) * b / TREND_BLOCKS
            : r.spot0 - (r.spot0 - r.target) * b / TREND_BLOCKS;
    }

    function _profitAt(bool isToken0Out, uint256 amountIn, uint256 market) internal view returns (int256 profit_) {
        (bool ok, uint128 quoted) = _quotedOut(isToken0Out, uint128(amountIn));
        if (!ok) return type(int256).min;
        profit_ = int256(_valueOf(isToken0Out, quoted, market)) - int256(_valueOf(!isToken0Out, amountIn, market));
    }

    function _bestSize(bool isToken0Out, uint256 market) internal view returns (uint256 amountIn_) {
        uint256 lo;
        uint256 hi = _reserveIn(isToken0Out) / 20;
        if (_profitAt(isToken0Out, hi / 10_000, market) <= 0) return 0;
        for (uint256 i; i < 40 && hi - lo > hi / 1e6; ++i) {
            uint256 m1 = lo + (hi - lo) / 3;
            uint256 m2 = hi - (hi - lo) / 3;
            if (_profitAt(isToken0Out, m1, market) < _profitAt(isToken0Out, m2, market)) lo = m1;
            else hi = m2;
        }
        amountIn_ = _profitAt(isToken0Out, lo, market) > 0 ? lo : 0;
    }

    function _arbitrage(uint256 market) internal returns (uint256 steps_) {
        for (uint256 d; d < 2; ++d) {
            bool isToken0Out = d == 0;
            uint256 amountIn = _bestSize(isToken0Out, market);
            if (amountIn == 0) continue;
            Step memory s = _swapSteps(arbitrageur, isToken0Out, amountIn);
            if (s.ok) return s.steps;
        }
    }

    function _noise(uint256 b) internal returns (Step memory s_) {
        uint256 seed = uint256(keccak256(abi.encode("noise", b)));
        bool isToken0Out = seed % 2 == 0;
        s_ = _swapSteps(trader, isToken0Out, _reserveIn(isToken0Out) * (5 + (seed >> 8) % 46) / 10_000);
    }

    function _refuses(bool isToken0Out, uint256 amountIn) internal returns (bool refused_) {
        uint256 snap = vm.snapshotState();
        uint256 scaleBefore = _scale();
        Step memory s = _swapSteps(attacker, isToken0Out, amountIn);
        refused_ = s.ok && s.steps == 0 && _oracleStamp() == vm.getBlockTimestamp() && _scale() == scaleBefore;
        vm.revertToStateAndDelete(snap);
    }

    function _smallestRefusedPush(bool isToken0Out, uint256 from) internal returns (bool found_, uint256 amountIn_) {
        uint256 cap = _reserveIn(isToken0Out) / 2;
        uint256 lo;
        uint256 hi = from == 0 ? _reserveIn(isToken0Out) / 1000 : from;
        if (_refuses(isToken0Out, hi)) {
            lo = hi / 2;
            while (lo != 0 && _refuses(isToken0Out, lo)) {
                (hi, lo) = (lo, lo / 2);
            }
        } else {
            while (!_refuses(isToken0Out, hi)) {
                if (hi >= cap) return (false, 0);
                (lo, hi) = (hi, hi * 2 > cap ? cap : hi * 2);
            }
        }
        for (uint256 i; i < 6 && hi - lo > hi / 100; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_refuses(isToken0Out, mid)) hi = mid;
            else lo = mid;
        }
        (found_, amountIn_) = (true, hi);
    }

    function _roundTrip(bool isToken0Out, uint256 amountIn)
        internal
        returns (bool held_, bool takenBack_, uint256 back_)
    {
        Step memory there = _swapSteps(attacker, isToken0Out, amountIn);
        Step memory home = _swapSteps(attacker, !isToken0Out, there.out);
        held_ = there.ok && home.ok && there.steps == 0 && home.steps == 0;
        takenBack_ = there.ok && home.ok && there.steps == 0 && home.steps == 1;
        back_ = home.out;
    }

    function _roundTripCost(bool isToken0Out, uint256 amountIn, uint256 market)
        internal
        returns (bool held_, bool takenBack_, uint256 cost_)
    {
        uint256 snap = vm.snapshotState();
        uint256 back;
        (held_, takenBack_, back) = _roundTrip(isToken0Out, amountIn);
        vm.revertToStateAndDelete(snap);
        cost_ = back >= amountIn ? 0 : _valueOf(!isToken0Out, amountIn - back, market);
    }

    function _cheapestHeldPush(Trend memory r, uint256 market)
        internal
        returns (bool found_, bool isToken0Out_, uint256 pushIn_)
    {
        uint256 cheapest = type(uint256).max;
        for (uint256 d; d < 2; ++d) {
            bool isToken0Out = d == 0;
            (bool refused, uint256 amountIn) =
                _smallestRefusedPush(isToken0Out, isToken0Out ? r.lastPush0 : r.lastPush1);
            if (!refused) continue;
            ++r.refused;
            if (isToken0Out) r.lastPush0 = amountIn;
            else r.lastPush1 = amountIn;
            (bool held, bool takenBack, uint256 cost) = _roundTripCost(isToken0Out, amountIn, market);
            if (takenBack) ++r.wayBackStepped;
            if (held) ++r.roundTripsHeld;
            if (held && cost < cheapest) {
                (found_, isToken0Out_, pushIn_, cheapest) = (true, isToken0Out, amountIn, cost);
            }
        }
    }

    function _holdWithAPush(Trend memory r, uint256 b, uint256 market) internal {
        uint256 snap = vm.snapshotState();
        bool wouldStep = _noise(b).steps == 1;
        vm.revertToStateAndDelete(snap);
        if (!wouldStep) return;
        (bool found, bool pushIsToken0Out, uint256 pushIn) = _cheapestHeldPush(r, market);
        if (!found) return;
        (bool kept,, uint256 back) = _roundTrip(pushIsToken0Out, pushIn);
        assertTrue(kept, "the push and its way back take no step");
        r.attackerPaid += _valueOf(!pushIsToken0Out, pushIn, market);
        r.attackerReceived += _valueOf(!pushIsToken0Out, back, market);
        ++r.held;
        if (_lastStep() < vm.getBlockTimestamp()) ++r.refusedLeftOpen;
    }

    function _minimumLoan(bool isToken0, int24 margin) internal returns (bool ok_) {
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(attacker, _unit(!isToken0));
        (uint128 min0, uint128 min1) = _p().getMinTokenAmounts();
        BorrowParams memory params = _borrowParams(isToken0, isToken0 ? min0 : min1, margin);
        (params.owner, params.to) = (attacker, attacker);
        vm.startPrank(attacker);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(params) returns (LoanId id, uint128 collateralIn, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ladder.push(id);
            ladderCollateral.push(collateralIn);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _placeLadder(Trend memory r) internal {
        (uint64 lnBase,,,) = _p().getTickGrid();
        uint256 trendTicks = 0.0488e18 / uint256(lnBase) + 2;
        uint256 stride = trendTicks / (2 * TREND_BLOCKS) + 1;
        for (uint256 m; m <= trendTicks; m += stride) {
            _minimumLoan(!r.up, int24(int256(m)));
        }
    }

    function _bookLiquidatedLoans(Trend memory r, uint256 market) internal {
        (uint128 min0, uint128 min1) = _p().getMinTokenAmounts();
        while (r.nextLoan < ladder.length && !LoanBook.getIsLoanActive(_p(), ladder[r.nextLoan])) {
            r.attackerPaid += _valueOf(r.up, ladderCollateral[r.nextLoan], market);
            r.attackerReceived += _valueOf(!r.up, r.up ? min1 : min0, market);
            ++r.nextLoan;
        }
    }

    function _block(Trend memory r, uint256 b) internal {
        _nextBlock(BLOCK_TIME);
        uint256 market = _marketAt(r, b);
        if (r.mode == PUSHES && b <= TREND_BLOCKS) _holdWithAPush(r, b, market);
        Step memory first = _noise(b);
        if (first.refreshes != 0) ++r.liquidated;
        r.steps += first.steps + _arbitrage(market);
        if (r.mode == LADDER) _bookLiquidatedLoans(r, market);
        _check(string.concat(r.mode == HONEST ? "honest, block " : "attacked, block ", vm.toString(b)));
    }

    function trendCase(Shape memory s, bool up, uint8 mode) external returns (Trend memory r_) {
        _openMarketPool(s);
        (r_.up, r_.mode, r_.spot0) = (up, mode, pair.spotWad());
        r_.target = up ? r_.spot0 * (10_000 + TREND_BPS) / 10_000 : r_.spot0 * (10_000 - TREND_BPS) / 10_000;
        if (mode == LADDER) _placeLadder(r_);
        for (uint256 b = 1; b <= TREND_BLOCKS + 1 + CATCH_UP_BLOCKS; ++b) {
            _block(r_, b);
        }
        (uint256 r0, uint256 r1) = _p().getReserves();
        r_.wealth = r0 + r1 * r_.target / 1e18;
    }

    function _trend(Shape memory s, bool up, uint8 mode) internal returns (Trend memory r_) {
        uint256 snap = vm.snapshotState();
        r_ = this.trendCase(s, up, mode);
        vm.revertToStateAndDelete(snap);
    }

    function _assertHoldAttempt(Trend memory h, Trend memory a, string memory what) internal pure {
        assertLe(a.attackerReceived, a.attackerPaid, string.concat(what, ": the attacker never ends with a profit"));
        if (a.held + a.liquidated == 0) {
            assertEq(
                a.wealth, h.wealth, string.concat(what, ": nothing refused, the LPs end where the honest run does")
            );
            assertEq(a.steps, h.steps, string.concat(what, ": and the pool steps as often"));
        }
    }

    function _assertPushes(Trend memory h, Trend memory a, string memory what) internal pure {
        _assertHoldAttempt(h, a, what);
        assertEq(
            a.roundTripsHeld + a.wayBackStepped,
            a.refused,
            string.concat(what, ": a refused push leaves the step open, or its way back takes it")
        );
        assertEq(
            a.refusedLeftOpen, a.held, string.concat(what, ": every refused round trip left the block's step open")
        );
        uint256 cost = a.attackerPaid - a.attackerReceived;
        if (h.wealth > a.wealth) assertLt(h.wealth - a.wealth, cost, string.concat(what, ": LP loss under the cost"));
    }

    function _assertLadder(Trend memory h, Trend memory a, string memory what) internal pure {
        _assertHoldAttempt(h, a, what);
        assertGe(a.liquidated, LADDER_BLOCKS, string.concat(what, ": the ladder's liquidations run in many blocks"));
        assertEq(a.steps, h.steps, string.concat(what, ": the pool steps exactly as often as without the ladder"));
        assertGe(a.wealth, h.wealth, string.concat(what, ": the LPs end no poorer than without the ladder"));
    }

    function _holdAttempts(uint256 curve, bool up, bool pushes) internal {
        Shape memory s = _shape(curve);
        s.tier = LADDER_TIER;
        string memory what = string.concat(_shapeName(s), up ? ", market up 5 %" : ", market down 5 %");
        Trend memory honest = _trend(s, up, HONEST);
        if (pushes) {
            Trend memory pushed = _trend(s, up, PUSHES);
            _assertPushes(honest, pushed, string.concat(what, ", refused pushes"));
        }
        Trend memory laddered = _trend(s, up, LADDER);
        _assertLadder(honest, laddered, string.concat(what, ", ladder of minimum loans"));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRepegSpentStepTest is UniPoolPairRepegSpentStepFixture {
    function test_repeg_firstSwapRefusedByTheProfitGate_leavesTheStepToALaterCallOfItsBlock_defaultCurve() public {
        _assertRefusals(_refusalsOn(4, 5), 2);
    }

    function test_repeg_everyCurve_firstSwapRefusedByTheProfitGate_aLaterCallOfItsBlockTakesTheStep() public {
        _assertRefusals(_refusalsOn(0, CURVES), 2 * CURVES);
    }

    function test_repeg_liquidationFirstInTheBlock_leavesTheStepToALaterCall_defaultCurveBothLoanSides() public {
        _assertDelays(_liquidationDelaysOn(4, 5), 4);
    }

    function test_repeg_everyCurve_liquidationFirstInTheBlock_aLaterCallTakesTheStep_bothLoanSides() public {
        _assertDelays(_liquidationDelaysOn(0, CURVES), 2 * CURVES);
    }

    function test_repeg_onlyAStepSpendsTheBlocksStep_everyOtherCallLeavesItOpen_defaultCurve() public {
        (uint256 open, uint256 liquidated) = _spendersOn(4, 5);
        assertEq(open, 2 * KINDS, "every call, both directions");
        assertEq(liquidated, 4, "both liquidation doors, both loan sides");
    }

    function test_repeg_everyCurve_onlyAStepSpendsTheBlocksStep() public {
        (uint256 open, uint256 liquidated) = _spendersOn(0, CURVES);
        assertGe(open, 2 * CURVES * (KINDS - 2), "every call, every curve, both directions");
        assertGe(liquidated, 2 * CURVES, "liquidations reached on every curve");
    }

    function test_repeg_fivePercentTrend_aLadderOfMinimumLoans_neverHoldsTheStep_defaultCurve() public {
        _holdAttempts(4, false, false);
    }

    function test_repeg_everyCurve_fivePercentTrend_refusedPushesOrAMinimumLoanLadder_neverHoldTheStep_bothDirections()
        public
    {
        for (uint256 curve; curve < CURVES; ++curve) {
            _holdAttempts(curve, true, true);
            _holdAttempts(curve, false, true);
        }
    }
}

contract UniPoolPairRepegSpentStepHandler {
    UniPoolPairRepegSpentStepInvariantBase internal immutable SUITE;

    constructor(UniPoolPairRepegSpentStepInvariantBase suite) {
        SUITE = suite;
    }

    function swap(uint256 seed) external {
        SUITE.actSwap(seed);
    }

    function push(uint256 seed) external {
        SUITE.actPush(seed);
    }

    function fill(uint256 seed) external {
        SUITE.actFill(seed);
    }

    function donate(uint256 seed) external {
        SUITE.actDonate(seed);
    }

    function borrow(uint256 seed) external {
        SUITE.actBorrow(seed);
    }

    function settle(uint256 seed) external {
        SUITE.actSettle(seed);
    }

    function force() external {
        SUITE.actForce();
    }

    function nextBlock(uint256 seed) external {
        SUITE.actNextBlock(seed);
    }

    function sameSecondBlock() external {
        SUITE.actSameSecondBlock();
    }
}

abstract contract UniPoolPairRepegSpentStepInvariantBase is UniPoolPairRepegSpentStepFixture {
    struct Before {
        uint256 scale;
        uint256 virtualPrice;
        uint256 xcpProfit;
    }

    UniPoolPairRepegSpentStepHandler internal handler;
    uint256 internal lastStepSeen;
    uint256 internal stampSeen;
    uint256 internal movesAtStamp;
    uint256 internal maxMovesAtAStamp;
    uint256 internal stepsAfterTheBlocksStep;
    uint256 internal stepDateMismatches;
    uint256 internal unexplainedVirtualPriceFalls;
    uint256 internal unexplainedProfitFalls;
    uint256 internal previewMismatches;
    uint256 internal liquidationsThatBlockedAStep;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public override {
        super.setUp();
        _openEveryStep(_invariantShape());
        _placeWalls(true);
        lastStepSeen = _lastStep();
        handler = new UniPoolPairRepegSpentStepHandler(this);
        bytes4[] memory selectors = new bytes4[](11);
        selectors[0] = UniPoolPairRepegSpentStepHandler.swap.selector;
        selectors[1] = UniPoolPairRepegSpentStepHandler.swap.selector;
        selectors[2] = UniPoolPairRepegSpentStepHandler.push.selector;
        selectors[3] = UniPoolPairRepegSpentStepHandler.fill.selector;
        selectors[4] = UniPoolPairRepegSpentStepHandler.donate.selector;
        selectors[5] = UniPoolPairRepegSpentStepHandler.borrow.selector;
        selectors[6] = UniPoolPairRepegSpentStepHandler.settle.selector;
        selectors[7] = UniPoolPairRepegSpentStepHandler.force.selector;
        selectors[8] = UniPoolPairRepegSpentStepHandler.nextBlock.selector;
        selectors[9] = UniPoolPairRepegSpentStepHandler.nextBlock.selector;
        selectors[10] = UniPoolPairRepegSpentStepHandler.sameSecondBlock.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function _before() internal returns (Before memory b_) {
        (b_.scale, b_.virtualPrice, b_.xcpProfit) = (_scale(), _virtualPrice(), _xcpProfit());
        vm.recordLogs();
    }

    function _observe(Before memory b) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 stamp = vm.getBlockTimestamp();
        if (stamp != stampSeen) (stampSeen, movesAtStamp) = (stamp, 0);
        bool refreshed;
        bool stepped;
        bool forced;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.CurveCheckpointRefreshed.selector) {
                refreshed = true;
            } else if (topic == IUniPoolPairCore.RepegCommitted.selector) {
                if (lastStepSeen == stamp) ++stepsAfterTheBlocksStep;
                (stepped, lastStepSeen) = (true, stamp);
            } else if (topic == IUniPoolPairCore.RepegForced.selector) {
                (forced, lastStepSeen) = (true, stamp);
            }
        }
        if (_scale() != b.scale && !forced) ++movesAtStamp;
        if (movesAtStamp > maxMovesAtAStamp) maxMovesAtAStamp = movesAtStamp;
        if (_lastStep() != lastStepSeen) ++stepDateMismatches;
        if (_virtualPrice() < b.virtualPrice && !refreshed && !stepped && !forced) ++unexplainedVirtualPriceFalls;
        if (_xcpProfit() < b.xcpProfit && !refreshed) ++unexplainedProfitFalls;
        if (refreshed && lastStepSeen != stamp) _aLaterCallStillSteps();
    }

    function _aLaterCallStillSteps() internal {
        (bool found, uint256 amount0, uint256 amount1) = _fundingDonation();
        if (!found) return;
        uint256 snap = vm.snapshotState();
        (bool committed,) = _donate(amount0, amount1);
        bool stepped = committed && _lastStep() == vm.getBlockTimestamp();
        vm.revertToStateAndDelete(snap);
        if (!stepped) ++liquidationsThatBlockedAStep;
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        Before memory b = _before();
        _swapAs(taker, isToken0Out, _reserveIn(isToken0Out) * (1 + (seed >> 8) % 2000) / 10_000);
        _observe(b);
    }

    function actPush(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        Before memory b = _before();
        _swapAs(taker, isToken0Out, _reserveIn(isToken0Out) / 4);
        _observe(b);
    }

    function actFill(uint256 seed) external {
        if (wallTicks.length == 0) return;
        Before memory b = _before();
        _fillWall(
            wallsSellToken0, wallTicks[seed % wallTicks.length], uint128(_unit(!wallsSellToken0) * (1 + seed % 200))
        );
        _observe(b);
    }

    function _refusesOneWeiLess(uint256 amount0, uint256 amount1) internal returns (bool refused_) {
        uint256 snap = vm.snapshotState();
        (bool ok,) = _donate(amount0 == 0 ? 0 : amount0 - 1, amount1 == 0 ? 0 : amount1 - 1);
        refused_ = !ok;
        vm.revertToStateAndDelete(snap);
    }

    function actDonate(uint256 seed) external {
        Preview memory v = _preview();
        bool quoted = v.gatePassed || v.need0 < type(uint128).max || v.need1 < type(uint128).max;
        if (quoted && lastStepSeen == vm.getBlockTimestamp()) ++previewMismatches;
        (uint256 amount0, uint256 amount1) = v.gatePassed
            ? (uint256(1), uint256(0))
            : v.need0 < type(uint128).max ? (v.need0, uint256(0)) : (uint256(0), v.need1);
        if (!quoted) {
            (uint256 r0,) = _p().getReserves();
            (amount0, amount1) = (r0 * (1 + seed % 100) / 1000, 0);
        } else if (!v.gatePassed && !_refusesOneWeiLess(amount0, amount1)) {
            ++previewMismatches;
        }
        Before memory b = _before();
        (bool committed,) = _donate(amount0, amount1);
        _observe(b);
        if (committed != quoted || (committed && _scale() != v.candidate)) ++previewMismatches;
    }

    function actBorrow(uint256 seed) external {
        (uint256 r0, uint256 r1) = _p().getReserves();
        bool isToken0 = seed % 2 == 0;
        Before memory b = _before();
        _tryBorrowTight(
            isToken0, uint128((isToken0 ? r0 : r1) * (1 + (seed >> 8) % 30) / 1000), int24(int256(1 + (seed >> 16) % 4))
        );
        _observe(b);
    }

    function actSettle(uint256 seed) external {
        Before memory b = _before();
        if (seed % 2 == 0) pair.stabilize();
        else pair.liquidate();
        _observe(b);
    }

    function actForce() external {
        Before memory b = _before();
        factory.forceRepeg(_pairList());
        _observe(b);
    }

    function actNextBlock(uint256 seed) external {
        _nextBlock(1 + seed % 600);
    }

    function actSameSecondBlock() external {
        vm.roll(vm.getBlockNumber() + 1);
    }

    function invariant_aSecondMovesTheScaleAtMostOnceOutsideForceRepeg() public view {
        assertLe(maxMovesAtAStamp, 1, "one price scale move per second at most, forceRepeg aside");
    }

    function invariant_noStepAfterTheSecondsStep() public view {
        assertEq(stepsAfterTheBlocksStep, 0, "a step after a step, forced or not, of the same second");
    }

    function invariant_theStepsDateIsTheLastStepsBlock() public view {
        assertEq(stepDateMismatches, 0, "the stored step date is not the last step's");
    }

    function invariant_aLiquidationNeverBlocksALaterStepInItsBlock() public view {
        assertEq(liquidationsThatBlockedAStep, 0, "after a liquidation, the previewed step did not commit");
    }

    function invariant_poolIsNeverShort() public {
        _check("step date");
    }

    function invariant_virtualPriceFallsOnlyThroughALiquidationOrAStep() public view {
        assertEq(unexplainedVirtualPriceFalls, 0, "the virtual price fell with no liquidation and no step");
    }

    function invariant_profitFallsOnlyThroughALiquidation() public view {
        assertEq(unexplainedProfitFalls, 0, "xcpProfit fell with no liquidation re-baseline");
    }

    function invariant_previewRepegIsWhatDonateDoes() public view {
        assertEq(previewMismatches, 0, "previewRepeg and repegDonate disagree");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairRepegSpentStepInvariantDefaultCurve is UniPoolPairRepegSpentStepInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _shape(4);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairRepegSpentStepInvariantFlatCurve is UniPoolPairRepegSpentStepInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _shape(0);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairRepegSpentStepInvariantKneeCurve is UniPoolPairRepegSpentStepInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _shape(5);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairRepegSpentStepInvariantSteepCurve is UniPoolPairRepegSpentStepInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _shape(8);
    }
}

