// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";

import { FillTickParams, OrderFilledData, SwapParams, TickFill } from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { logsHash, netStorageWrites } from "../utils/StateDiff.sol";
import {
    BatchCell,
    BatchOutcome,
    UniPoolPairBatchSettledPreambleFixture
} from "./UniPoolPairBatchSettledPreambleFixture.t.sol";
import { randomBatchCell } from "./UniPoolPairBatchSettledPreambleFuzz.t.sol";

struct FillBook {
    bool isToken0Out;
    uint128 amountIn;
    TickFill[] fills;
}

struct SyncTrail {
    bytes[8] last;
    uint256 firstAccrualSpot;
}

struct FillOutcome {
    BatchOutcome run;
    uint256 amountOut;
    uint256 amountInUsed;
    SyncTrail syncs;
    uint256 lentFills;
    uint256 cellFills;
    uint256 liquidationsAfterAFill;
}

struct FillTally {
    uint256 landed;
    uint256 shortOutput;
    uint256 spentBudget;
    uint256 otherReverts;
    uint256 lentFills;
    uint256 cellFills;
    uint256 liquidationsAfterAFill;
    uint256 partialBudgets;
}

abstract contract UniPoolPairFillTicksFixture is UniPoolPairBatchSettledPreambleFixture {
    uint8 internal constant WALL_UNLENT = 1;
    uint8 internal constant WALL_LENT = 2;
    uint8 internal constant WALL_CELL = 4;
    uint256 internal constant SYNC_GROUPS = 8;
    uint256 internal constant ACCRUAL_GROUP = 2;

    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: OnePercentGrid.TIER, curve: 4, decimals: 0, fees: 0 });
    }

    function _wallAmount(bool inputIsToken0) internal view returns (uint128 amount_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        amount_ = uint128((inputIsToken0 ? r0 : r1) / 400);
    }

    function _place(bytes memory data) internal returns (bool ok_) {
        vm.prank(maker);
        bytes memory ret;
        (ok_, ret) = address(pair).call(data);
        if (ok_) OrderBook.keepReturned(address(pair), data, ret);
    }

    function _wall(bool inputIsToken0, int24 tick, uint8 types) internal returns (uint8 placed_) {
        uint128 amount = _wallAmount(inputIsToken0);
        if (
            types & WALL_UNLENT != 0
                && _place(abi.encodeCall(IUniPoolPairCore.placeOrder, (inputIsToken0, tick, amount, false, address(0))))
        ) placed_ |= WALL_UNLENT;
        if (
            types & WALL_LENT != 0
                && _place(abi.encodeCall(IUniPoolPairCore.placeOrder, (inputIsToken0, tick, amount, true, address(0))))
        ) placed_ |= WALL_LENT;
        if (
            types & WALL_CELL != 0
                && _place(
                    abi.encodeCall(
                        IUniPoolPairCore.placeLiquidity,
                        (tick, inputIsToken0 ? amount : 0, inputIsToken0 ? 0 : amount, 0, address(0))
                    )
                )
        ) placed_ |= WALL_CELL;
    }

    function _tickAway(bool isToken0Out, uint256 steps) internal view returns (int24 tick_) {
        int24 spot = _spotTick();
        int24 offset = int24(int256(steps));
        tick_ = isToken0Out ? spot - offset : spot + offset;
    }

    function _offer(bool isToken0Out) internal view returns (uint128 offer_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        offer_ = uint128(isToken0Out ? r1 : r0);
    }

    function _quote(bool isToken0Out, int24 tick) internal view returns (uint128 out_, uint128 used_) {
        try pair.quoteFillTick(isToken0Out, tick, _offer(isToken0Out)) returns (uint128 out, uint128 used) {
            (out_, used_) = (out, used);
        } catch { }
    }

    function _uniform(bool isToken0Out, uint256 n, uint8 types) internal returns (FillBook memory b_) {
        b_.isToken0Out = isToken0Out;
        b_.fills = new TickFill[](n);
        int24 first = _tickAway(isToken0Out, 1);
        for (uint256 i; i < n; ++i) {
            int24 tick = isToken0Out ? first - int24(int256(i)) : first + int24(int256(i));
            _wall(isToken0Out, tick, types);
            b_.fills[i].tick = tick;
        }
    }

    function _priced(FillBook memory b, uint256 budgetBps, uint256 floorBps) internal view {
        uint256 total;
        for (uint256 i; i < b.fills.length; ++i) {
            (uint128 out, uint128 used) = _quote(b.isToken0Out, b.fills[i].tick);
            total += used;
            b.fills[i].amountOut = uint128(uint256(out) * floorBps / 10_000);
        }
        b.amountIn = uint128(total * budgetBps / 10_000 + 1);
    }

    function _chainCall(FillBook memory b, uint256 i, uint256 used) internal returns (bool ok_, bytes memory ret_) {
        FillTickParams memory params = FillTickParams({
            isToken0Out: b.isToken0Out,
            tick: b.fills[i].tick,
            amountIn: b.amountIn - uint128(used),
            amountOut: b.fills[i].amountOut,
            to: taker
        });
        vm.prank(taker);
        (ok_, ret_) = address(pair).call(abi.encodeCall(IUniPoolPairCore.fillTick, (params)));
    }

    function _chainStep(FillBook memory b, uint256 i, FillOutcome memory f) internal {
        (f.run.ok, f.run.ret) = _chainCall(b, i, f.amountInUsed);
        if (!f.run.ok) return;
        (uint128 out, uint128 used) = abi.decode(f.run.ret, (uint128, uint128));
        f.amountOut += out;
        f.amountInUsed += used;
        _backed("chain step", i + 1);
    }

    function _runFillChain(FillBook memory b) internal returns (FillOutcome memory f_) {
        _start();
        f_.run.ok = true;
        for (uint256 i; i < b.fills.length && f_.run.ok; ++i) {
            _chainStep(b, i, f_);
        }
        _finishFill(f_);
        _settle(f_.run, "chain", 0);
    }

    function _runFillBatch(FillBook memory b) internal returns (FillOutcome memory f_) {
        _start();
        vm.prank(taker);
        (f_.run.ok, f_.run.ret) =
            address(pair).call(abi.encodeCall(IUniPoolPairCore.fillTicks, (b.isToken0Out, b.amountIn, b.fills, taker)));
        if (f_.run.ok) (f_.amountOut, f_.amountInUsed) = abi.decode(f_.run.ret, (uint256, uint128));
        _finishFill(f_);
        _settle(f_.run, "batch", 0);
    }

    function _finishFill(FillOutcome memory f) internal {
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory domain;
        (f.syncs, domain) = _splitSyncs(logs);
        _digest(f.run, accesses, domain);
        _countFills(f, domain);
    }

    function _syncGroup(Vm.Log memory l) internal view returns (uint256 group_) {
        group_ = SYNC_GROUPS;
        if (l.emitter != address(pair) || l.topics.length == 0) return group_;
        bytes32 t = l.topics[0];
        if (t == IUniPoolPairCore.ReserveSync.selector) return 0;
        if (t == IUniPoolPairCore.OracleSync.selector) return 1;
        if (t == IUniPoolPairCore.AccrualSync.selector) return 2;
        if (t == IUniPoolPairCore.FeeSync.selector) return 3;
        if (t == IUniPoolPairCore.DebtSync.selector) return l.topics[1] != bytes32(0) ? 4 : 5;
        if (t == IUniPoolPairCore.SharesSync.selector) return l.topics[1] != bytes32(0) ? 6 : 7;
    }

    function _splitSyncs(Vm.Log[] memory logs) internal view returns (SyncTrail memory t_, Vm.Log[] memory domain_) {
        domain_ = new Vm.Log[](logs.length);
        uint256 n;
        bool accrued;
        for (uint256 i; i < logs.length; ++i) {
            uint256 group = _syncGroup(logs[i]);
            if (group == SYNC_GROUPS) {
                domain_[n++] = logs[i];
                continue;
            }
            t_.last[group] = logs[i].data;
            if (group == ACCRUAL_GROUP && !accrued) {
                accrued = true;
                t_.firstAccrualSpot = _accrualSpot(logs[i].data);
            }
        }
        assembly ("memory-safe") {
            mstore(domain_, n)
        }
    }

    function _accrualSpot(bytes memory data) internal pure returns (uint256 spot_) {
        (,,,,,, spot_) = abi.decode(data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
    }

    function _accrualState(bytes memory data) internal pure returns (bytes32 state_) {
        if (data.length == 0) return state_;
        (uint256 m0, uint256 m1, uint256 l0, uint256 l1, uint256 buy, uint256 sell,) =
            abi.decode(data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        state_ = keccak256(abi.encode(m0, m1, l0, l1, buy, sell));
    }

    function _assertSameSyncs(string memory label, SyncTrail memory chain, SyncTrail memory batch) internal pure {
        string[8] memory names = [
            "ReserveSync",
            "OracleSync",
            "AccrualSync",
            "FeeSync",
            "DebtSync 0",
            "DebtSync 1",
            "SharesSync 0",
            "SharesSync 1"
        ];
        for (uint256 g; g < SYNC_GROUPS; ++g) {
            string memory what = string.concat(label, ": the last ", names[g]);
            if (g != ACCRUAL_GROUP) {
                assertEq(batch.last[g], chain.last[g], what);
                continue;
            }
            assertEq(batch.last[g].length, chain.last[g].length, what);
            assertEq(_accrualState(batch.last[g]), _accrualState(chain.last[g]), what);
            if (batch.last[g].length != 0) {
                assertEq(
                    _accrualSpot(batch.last[g]),
                    chain.firstAccrualSpot,
                    string.concat(label, ": the batch's band spot is the one band advance of the call")
                );
            }
        }
    }

    function _countFills(FillOutcome memory f, Vm.Log[] memory domain) internal view {
        bool filled;
        for (uint256 i; i < domain.length; ++i) {
            if (domain[i].emitter != address(pair) || domain[i].topics.length == 0) continue;
            bytes32 t = domain[i].topics[0];
            if (t == IUniPoolPairCore.TickFilled.selector) {
                filled = true;
            } else if (t == IUniPoolPairCore.OrderFilled.selector) {
                if (abi.decode(domain[i].data, (OrderFilledData)).isLent) ++f.lentFills;
            } else if (t == IUniPoolPairCore.OrderFlipped.selector) {
                ++f.cellFills;
            } else if (filled && t == IUniPoolPairCore.LiquidatedTick.selector) {
                ++f.liquidationsAfterAFill;
            }
        }
    }

    function _assertSameFill(string memory label, FillOutcome memory chain, FillOutcome memory batch) internal pure {
        assertEq(batch.run.ok, chain.run.ok, string.concat(label, ": outcome"));
        if (!chain.run.ok) {
            assertEq(batch.run.ret, chain.run.ret, string.concat(label, ": revert data"));
            assertEq(batch.run.slots, 0, string.concat(label, ": a reverted batch writes nothing"));
            return;
        }
        assertEq(batch.amountOut, chain.amountOut, string.concat(label, ": output"));
        assertEq(batch.amountInUsed, chain.amountInUsed, string.concat(label, ": input used"));
        _assertSameLedger(label, chain.run, batch.run);
        assertEq(batch.run.dueAfter, chain.run.dueAfter, string.concat(label, ": a tick left due"));
        assertEq(batch.run.writes, chain.run.writes, string.concat(label, ": storage"));
        assertEq(batch.run.slots, chain.run.slots, string.concat(label, ": slots"));
        assertEq(batch.run.logs, chain.run.logs, string.concat(label, ": every log but Sync"));
        assertEq(batch.run.logCount, chain.run.logCount, string.concat(label, ": log count but Sync"));
        _assertSameSyncs(label, chain.syncs, batch.syncs);
        assertEq(batch.run.views, chain.run.views, string.concat(label, ": views"));
        assertEq(batch.run.preambles, chain.run.preambles, string.concat(label, ": one preamble per fill"));
    }

    function compareFillsInItsOwnFrame(string memory what, FillBook memory b)
        external
        returns (FillOutcome memory chain_, FillOutcome memory batch_)
    {
        require(msg.sender == address(this), "the fixture's own frame");
        uint256 root = vm.snapshotState();
        chain_ = _runFillChain(b);
        vm.revertToState(root);
        batch_ = _runFillBatch(b);
        _assertSameFill(_label(what), chain_, batch_);
        _assertPoolNotShort(_label(what));
    }

    function _compareFills(string memory what, FillBook memory b) internal returns (FillOutcome memory batch_) {
        (, batch_) = this.compareFillsInItsOwnFrame(what, b);
    }

    function _tallied(FillTally memory t, FillOutcome memory f, FillBook memory b) internal pure {
        if (f.run.ok) {
            ++t.landed;
            if (f.amountInUsed == b.amountIn) ++t.partialBudgets;
        } else if (bytes4(f.run.ret) == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector) {
            ++t.shortOutput;
        } else if (bytes4(f.run.ret) == IUniPoolPairCore.UniPoolPairInvalidAmount.selector) {
            ++t.spentBudget;
        } else {
            ++t.otherReverts;
        }
        t.lentFills += f.lentFills;
        t.cellFills += f.cellFills;
        t.liquidationsAfterAFill += f.liquidationsAfterAFill;
    }

    function _randomBook() internal returns (FillBook memory b_) {
        b_.isToken0Out = _rand(2) == 0;
        uint256 n = 1 + _rand(8);
        b_.fills = new TickFill[](n);
        uint256 steps = 1 + _rand(2);
        for (uint256 i; i < n; ++i) {
            uint256 kind = _rand(12);
            if (kind == 0 && i != 0) {
                b_.fills[i].tick = b_.fills[i - 1].tick;
                continue;
            }
            int24 tick = _tickAway(b_.isToken0Out, steps);
            steps += 1 + _rand(2);
            if (kind != 1) _wall(b_.isToken0Out, tick, uint8(1 + _rand(7)));
            b_.fills[i].tick = tick;
        }
    }

    function _randomState(FillBook memory b) internal {
        _warp(_rand(3) == 0 ? 0 : 1 + _rand(2 days));
        if (_rand(3) == 0) _push(!b.isToken0Out, 1 + _rand(5), PairConstants.HARD_MAX_FILL_TICKS);
        bool loans = _rand(2) == 0;
        if (loans) {
            _ladder(borrower, true, 1 + _rand(3), int16(int256(1 + _rand(20))), 1);
            _ladder(borrower2, false, 1 + _rand(3), int16(int256(1 + _rand(20))), 1);
        }
        if (_rand(5) == 0) _push(b.isToken0Out, 1 + _rand(5), 1);
        if (loans && _rand(2) == 0) _toTheEdge(b.isToken0Out);
    }

    function _push(bool isToken0Out, uint256 percent, uint16 fillCap) internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        SwapParams memory push = SwapParams({
            amountIn: uint128((isToken0Out ? r1 : r0) * percent / 100),
            amountOut: 0,
            isToken0Out: isToken0Out,
            to: taker2,
            callBackData: ""
        });
        vm.prank(taker2);
        try pair.swap(push, fillCap) { } catch { }
    }

    function _randomTerms(FillBook memory b) internal {
        uint256 budget = _rand(10);
        uint256 budgetBps = budget < 6 ? 10_100 : budget < 9 ? 3000 + _rand(6500) : 1 + _rand(200);
        uint256 floors = _rand(4);
        _priced(b, budgetBps, floors == 0 ? 0 : floors == 1 ? 9950 : 1);
        if (_rand(8) == 0) {
            uint256 k = _rand(b.fills.length);
            (uint128 out,) = _quote(b.isToken0Out, b.fills[k].tick);
            b.fills[k].amountOut = out + out / 20 + 1;
        }
    }

    function _randomRun(uint256 cellSeed, uint256 seed)
        internal
        returns (FillOutcome memory batch_, FillBook memory b_)
    {
        _openCell(randomBatchCell(cellSeed));
        _scenario(string.concat("fill run ", vm.toString(seed)));
        rng = seed;
        b_ = _randomBook();
        _randomState(b_);
        _randomTerms(b_);
        batch_ = _compareFills("random book", b_);
    }

    function _logTally(FillTally memory t) internal pure {
        console2.log("FILLTICKS|landed", t.landed);
        console2.log("FILLTICKS|short output", t.shortOutput);
        console2.log("FILLTICKS|budget spent before the last wall", t.spentBudget);
        console2.log("FILLTICKS|other reverts", t.otherReverts);
        console2.log("FILLTICKS|lent sub-bucket fills", t.lentFills);
        console2.log("FILLTICKS|cell flips", t.cellFills);
        console2.log("FILLTICKS|liquidations after a fill", t.liquidationsAfterAFill);
        console2.log("FILLTICKS|landed on the whole budget", t.partialBudgets);
    }
}

contract UniPoolPairFillTicksTest is UniPoolPairFillTicksFixture {
    uint256 internal constant SEEDED_RUNS = 48;

    function test_fillTicks_twentyWallsOfEveryTypeMatchTwentyFillTicks() public {
        FillBook memory b = _uniform(true, 20, WALL_UNLENT | WALL_LENT | WALL_CELL);
        _warp(1 days);
        _priced(b, 10_100, 9950);
        FillOutcome memory f = _compareFills("twenty walls, every type", b);
        assertTrue(f.run.ok, "the batch lands");
        assertGt(f.lentFills, 0, "lent sub-buckets filled");
        assertGt(f.cellFills, 0, "cells flipped");
    }

    function test_fillTicks_token1WallsAboveTheSpotMatchTheirFillTicks() public {
        FillBook memory b = _uniform(false, 6, WALL_UNLENT | WALL_LENT);
        _priced(b, 10_100, 9950);
        assertTrue(_compareFills("token1 walls", b).run.ok, "the batch lands");
    }

    function test_fillTicks_oneWallMatchesFillTick() public {
        FillBook memory b = _uniform(true, 1, WALL_UNLENT);
        _priced(b, 10_100, 9950);
        assertTrue(_compareFills("one wall", b).run.ok, "the batch lands");
    }

    function test_fillTicks_aBudgetEndingOnTheLastWallFillsItPartly() public {
        FillBook memory b = _uniform(true, 5, WALL_UNLENT);
        _priced(b, 9000, 0);
        FillOutcome memory f = _compareFills("partial last wall", b);
        assertTrue(f.run.ok, "the batch lands");
        assertEq(f.amountInUsed, b.amountIn, "the budget is spent");
    }

    function test_fillTicks_aBudgetSpentBeforeTheLastWallRevertsAsTheChainDoes() public {
        FillBook memory b = _uniform(true, 5, WALL_UNLENT);
        _priced(b, 5000, 0);
        FillOutcome memory f = _compareFills("spent budget", b);
        assertEq(bytes4(f.run.ret), IUniPoolPairCore.UniPoolPairInvalidAmount.selector, "the spent budget reverts");
    }

    function test_fillTicks_aFloorAboveAWallRevertsAsItsFillTick() public {
        FillBook memory b = _uniform(true, 4, WALL_UNLENT | WALL_LENT);
        _priced(b, 10_100, 9950);
        (uint128 out,) = _quote(true, b.fills[2].tick);
        b.fills[2].amountOut = out + out / 10;
        FillOutcome memory f = _compareFills("floor above a wall", b);
        assertEq(bytes4(f.run.ret), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "the third floor reverts");
    }

    function test_fillTicks_anEmptyTickRevertsAsItsFillTick() public {
        FillBook memory b = _uniform(true, 3, WALL_UNLENT);
        b.fills[1].tick = _tickAway(true, 30);
        _priced(b, 10_100, 0);
        FillOutcome memory f = _compareFills("empty tick", b);
        assertEq(bytes4(f.run.ret), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "the empty tick reverts");
    }

    function test_fillTicks_theSameTickTwiceFillsWhatTheFirstLeft() public {
        FillBook memory b = _uniform(true, 3, WALL_UNLENT | WALL_LENT);
        b.fills[2].tick = b.fills[1].tick;
        _priced(b, 10_100, 0);
        (uint128 out,) = _quote(true, b.fills[1].tick);
        b.amountIn = b.amountIn - uint128(uint256(b.amountIn) / 6);
        b.fills[1].amountOut = out / 3;
        _compareFills("the same tick twice", b);
    }

    function test_fillTicks_staleWallsPassedByASwapMatchTheirFillTicks() public {
        FillBook memory b = _uniform(true, 6, WALL_UNLENT | WALL_LENT);
        (, uint256 r1) = pair.getReserves();
        uint128 amount = _amountPassing(uint128(r1 / 10), 2, b.fills[5].tick);
        SwapParams memory push =
            SwapParams({ amountIn: amount, amountOut: 0, isToken0Out: true, to: taker2, callBackData: "" });
        vm.prank(taker2);
        pair.swap(push, 2);
        assertLt(_spotTick(), b.fills[5].tick, "the swap passed the book");
        FillBook memory stale = FillBook({ isToken0Out: true, amountIn: 0, fills: new TickFill[](4) });
        for (uint256 i; i < 4; ++i) {
            stale.fills[i].tick = b.fills[i + 2].tick;
        }
        _priced(stale, 10_100, 9950);
        assertTrue(_compareFills("stale walls", stale).run.ok, "the stale walls fill");
    }

    function test_fillTicks_anOutOfDomainTickRevertsAsItsFillTick() public {
        FillBook memory b = _uniform(true, 2, WALL_UNLENT);
        _priced(b, 10_100, 0);
        b.fills[1].tick = TickMath._minTick(tickGrid) - 1;
        FillOutcome memory f = _compareFills("out-of-domain tick", b);
        assertFalse(f.run.ok, "the batch reverts");
    }

    function test_fillTicks_withLoansEveryFillRunsItsPreamble() public {
        _ladder(borrower, true, 3, 6, 1);
        _ladder(borrower2, false, 3, 6, 1);
        FillBook memory b = _uniform(true, 8, WALL_UNLENT | WALL_CELL);
        _warp(3 hours);
        _priced(b, 10_100, 9950);
        FillOutcome memory f = _compareFills("with loans", b);
        assertTrue(f.run.ok, "the batch lands");
        assertEq(f.run.preambles, 8, "eight preambles");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTicks_aLoanTheFillsPushPastItsTickIsLiquidatedBeforeTheNextFill() public {
        _warp(1 hours);
        _push(true, 2, PairConstants.HARD_MAX_FILL_TICKS);
        _ladder(borrower2, false, 4, 6, 1);
        assertTrue(pair.getLowestTick1() != type(int24).max, "token1 loans are open");
        FillBook memory b = _uniform(false, 12, WALL_UNLENT | WALL_LENT | WALL_CELL);
        _toTheEdge(false);
        assertTrue(_nothingDueNow(), "nothing is due before the fills");
        _priced(b, 10_100, 0);
        FillOutcome memory f = _compareFills("loan at the edge", b);
        assertTrue(f.run.ok, "the batch lands");
        assertGt(f.liquidationsAfterAFill, 0, "a later preamble liquidates what an earlier fill made due");
    }

    function test_fillTicks_pausedFillTickPausesTheBatch() public {
        FillBook memory b = _uniform(true, 2, WALL_UNLENT);
        _priced(b, 10_100, 0);
        factory.pause(PairConstants.PAUSE_FILL_TICK, _pairs());
        FillOutcome memory f = _compareFills("paused", b);
        assertEq(
            f.run.ret,
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, PairConstants.PAUSE_FILL_TICK),
            "the fill bit pauses the batch"
        );
    }

    function test_fillTicks_anEmptyListReverts() public {
        TickFill[] memory none;
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.fillTicks(true, 1e18, none, taker);
    }

    function test_fillTicks_theZeroRecipientRevertsAsFillTick() public {
        FillBook memory b = _uniform(true, 2, WALL_UNLENT);
        _priced(b, 10_100, 0);
        uint256 root = vm.snapshotState();
        vm.prank(taker);
        (bool okChain, bytes memory retChain) = address(pair)
            .call(
                abi.encodeCall(
                    IUniPoolPairCore.fillTick,
                    (FillTickParams({
                        isToken0Out: true, tick: b.fills[0].tick, amountIn: b.amountIn, amountOut: 0, to: address(0)
                    }))
                )
            );
        vm.revertToState(root);
        vm.prank(taker);
        (bool okBatch, bytes memory retBatch) =
            address(pair).call(abi.encodeCall(IUniPoolPairCore.fillTicks, (true, b.amountIn, b.fills, address(0))));
        assertFalse(okChain, "the single fill reverts");
        assertEq(okBatch, okChain, "the batch reverts");
        assertEq(retBatch, retChain, "with the same error");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTicks_seededRunsOnDrawnCellsMatchTheirChain() public {
        FillTally memory t;
        for (uint256 i; i < SEEDED_RUNS; ++i) {
            uint256 root = vm.snapshotState();
            (FillOutcome memory f, FillBook memory b) = _randomRun(
                uint256(keccak256(abi.encode("fill cell", i))), uint256(keccak256(abi.encode("fill run", i)))
            );
            _tallied(t, f, b);
            vm.revertToState(root);
        }
        _logTally(t);
        assertGt(t.landed, SEEDED_RUNS / 4, "most runs land");
        assertGt(t.lentFills, 0, "lent sub-buckets filled");
        assertGt(t.cellFills, 0, "cells flipped");
        assertGt(t.shortOutput + t.spentBudget, 0, "some runs revert");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_fillTicks_anyBookOnAnyCellMatchesItsChain(uint256 cellSeed, uint256 seed) public {
        _randomRun(cellSeed, seed);
    }
}

struct RoutedFill {
    bool ok;
    bytes message;
    bytes32 writes;
    uint256 slots;
    bytes32 logs;
    uint256 logCount;
    SyncTrail syncs;
    uint256 out;
    uint256 paid;
}

contract UniPoolPairFillTicksRouterTest is UniPoolPairFillTicksFixture {
    bytes32 internal constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    uint256 internal constant SEEDED_ROUTED_RUNS = 16;

    UniPoolRouter internal router;

    function setUp() public override {
        super.setUp();
        router = deployRouter(
            owner,
            address(factory),
            address(new DeployPermit2().deployPermit2()),
            address(new WETH9()),
            address(0xE450),
            address(0),
            address(0)
        );
    }

    function unwrapRouterError(bytes calldata ret) external pure returns (bytes memory message_) {
        if (bytes4(ret) != IUniPoolRouter.RouterExecutionFailed.selector) return ret;
        (, message_) = abi.decode(ret[4:], (uint256, bytes));
    }

    function _tokens(FillBook memory b) internal view returns (IERC20 out_, IERC20 in_) {
        (out_, in_) = b.isToken0Out
            ? (IERC20(address(token0)), IERC20(address(token1)))
            : (IERC20(address(token1)), IERC20(address(token0)));
    }

    function _frontChain(FillBook memory b) internal view returns (bytes memory commands_, bytes[] memory inputs_) {
        uint256 n = b.fills.length;
        (, IERC20 tokenIn) = _tokens(b);
        commands_ = new bytes(n + 1);
        inputs_ = new bytes[](n + 1);
        for (uint256 i; i < n; ++i) {
            commands_[i] = bytes1(uint8(Commands.UNIPOOL_FILL_TICK));
            inputs_[i] = abi.encode(
                address(pair),
                b.isToken0Out,
                b.fills[i].tick,
                i == 0 ? uint256(b.amountIn) : ActionConstants.CONTRACT_BALANCE,
                b.fills[i].amountOut,
                taker,
                i == 0 ? IUniPoolModule.PaymentType.TransferFrom : IUniPoolModule.PaymentType.Transfer
            );
        }
        commands_[n] = bytes1(uint8(Commands.SWEEP));
        inputs_[n] = abi.encode(address(tokenIn), taker, uint256(0), uint256(0));
    }

    function _oneCommand(FillBook memory b) internal view returns (bytes memory commands_, bytes[] memory inputs_) {
        (, IERC20 tokenIn) = _tokens(b);
        commands_ = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FILL_TICKS)), bytes1(uint8(Commands.SWEEP)));
        inputs_ = new bytes[](2);
        inputs_[0] = abi.encode(
            address(pair), b.isToken0Out, uint256(b.amountIn), b.fills, taker, IUniPoolModule.PaymentType.TransferFrom
        );
        inputs_[1] = abi.encode(address(tokenIn), taker, uint256(0), uint256(0));
    }

    function _keptLogs(Vm.Log[] memory domain) internal view returns (Vm.Log[] memory kept_) {
        kept_ = new Vm.Log[](domain.length);
        uint256 n;
        for (uint256 i; i < domain.length; ++i) {
            bool transfer = domain[i].topics.length != 0 && domain[i].topics[0] == TRANSFER_TOPIC;
            if (domain[i].emitter == address(pair) || transfer) kept_[n++] = domain[i];
        }
        assembly ("memory-safe") {
            mstore(kept_, n)
        }
    }

    function _routed(FillBook memory b, bool batched) internal returns (RoutedFill memory r_) {
        (bytes memory commands, bytes[] memory inputs) = batched ? _oneCommand(b) : _frontChain(b);
        (IERC20 tokenOut, IERC20 tokenIn) = _tokens(b);
        (uint256 outBefore, uint256 inBefore) = (tokenOut.balanceOf(taker), tokenIn.balanceOf(taker));
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(taker);
        bytes memory ret;
        (r_.ok, ret) = address(router).call(abi.encodeWithSignature("execute(bytes,bytes[])", commands, inputs));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!r_.ok) r_.message = this.unwrapRouterError(ret);
        (r_.writes, r_.slots) = netStorageWrites(accesses);
        Vm.Log[] memory domain;
        (r_.syncs, domain) = _splitSyncs(logs);
        Vm.Log[] memory kept = _keptLogs(domain);
        (r_.logs, r_.logCount) = (logsHash(kept), kept.length);
        r_.out = tokenOut.balanceOf(taker) - outBefore;
        r_.paid = inBefore - tokenIn.balanceOf(taker);
        assertEq(tokenIn.balanceOf(address(router)), 0, "nothing left on the router");
    }

    function _compareRouted(string memory what, FillBook memory b) internal returns (RoutedFill memory batch_) {
        vm.startPrank(taker);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        uint256 root = vm.snapshotState();
        RoutedFill memory chain = _routed(b, false);
        vm.revertToState(root);
        batch_ = _routed(b, true);
        string memory label = _label(what);
        assertEq(batch_.ok, chain.ok, string.concat(label, ": outcome"));
        if (!chain.ok) {
            assertEq(batch_.message, chain.message, string.concat(label, ": the failed fill's error"));
            assertEq(batch_.slots, 0, string.concat(label, ": a reverted batch writes nothing"));
            return batch_;
        }
        assertEq(batch_.writes, chain.writes, string.concat(label, ": storage, every account"));
        assertEq(batch_.slots, chain.slots, string.concat(label, ": slots"));
        assertEq(batch_.logs, chain.logs, string.concat(label, ": the pair's logs but Sync, and every transfer"));
        assertEq(batch_.logCount, chain.logCount, string.concat(label, ": log count"));
        _assertSameSyncs(label, chain.syncs, batch_.syncs);
        assertEq(batch_.out, chain.out, string.concat(label, ": output received"));
        assertEq(batch_.paid, chain.paid, string.concat(label, ": input paid"));
        _assertPoolNotShort(label);
    }

    function test_fillTicks_routedTwentyWallsOfEveryTypeMatchTheFrontsChain() public {
        FillBook memory b = _uniform(true, 20, WALL_UNLENT | WALL_LENT | WALL_CELL);
        _warp(1 days);
        _priced(b, 10_100, 9950);
        assertTrue(_compareRouted("routed, twenty walls", b).ok, "the batch lands");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTicks_routedSeededRunsMatchTheFrontsChain() public {
        uint256 landed;
        for (uint256 i; i < SEEDED_ROUTED_RUNS; ++i) {
            uint256 root = vm.snapshotState();
            _openCell(randomBatchCell(uint256(keccak256(abi.encode("routed cell", i)))));
            _scenario(string.concat("routed run ", vm.toString(i)));
            FillBook memory b = _randomBook();
            _randomState(b);
            _randomTerms(b);
            if (_compareRouted("routed random book", b).ok) ++landed;
            vm.revertToState(root);
        }
        assertGt(landed, 0, "some routed runs land");
    }
}
