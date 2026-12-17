// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { BorrowParams, InitPairParams, LoanId, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { deployBeaconProxy } from "../utils/DeployArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { HumanSpecSplitSwapsFixture } from "./HumanSpecSplitSwaps.t.sol";

abstract contract HumanSpecRecenteringFixture is HumanSpecSplitSwapsFixture {
    uint8 internal constant DOOR_SWAP = 0;
    uint8 internal constant DOOR_FILL_TICK = 1;
    uint8 internal constant DOOR_DONATION = 2;
    uint8 internal constant DOORS = 3;
    uint256 internal constant DRIFT_WAIT = 240;

    address internal donor = address(0xD0D0);
    bool internal wallsSellToken0;

    struct Call {
        bool ok;
        uint256 steps;
        bytes4 refusal;
    }

    struct NextStep {
        bool available;
        uint256 center;
        bool open;
        uint256 donation0;
        uint256 donation1;
    }

    struct DoorTally {
        uint256 cases;
        uint256 laterCalls;
        uint256 nextBlocks;
    }

    function _stepDate() internal view returns (uint256 date_) {
        date_ = pair.lastStepTimestamp();
    }

    function _oracleDate() internal view returns (uint256 date_) {
        (,, date_,,) = _p().getOracleState();
    }

    function _oracle() internal view returns (uint256 oracle_) {
        (oracle_,,,,) = _p().getOracleState();
    }

    function _nextStep() internal view returns (NextStep memory n_) {
        try _p().previewRepeg() returns (
            bool available, uint256 center, uint256, bool open, uint256, uint256 donation0, uint256 donation1
        ) {
            n_ = NextStep({
                available: available, center: center, open: open, donation0: donation0, donation1: donation1
            });
        } catch { }
    }

    function _countOf(Vm.Log[] memory logs, bytes32 selector) internal view returns (uint256 n_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics.length != 0 && logs[i].topics[0] == selector) ++n_;
        }
    }

    function _doorName(uint8 door) internal pure returns (string memory name_) {
        name_ = door == DOOR_SWAP ? "swap" : door == DOOR_FILL_TICK ? "fillTick" : "donation";
    }

    function _presetLabel(uint256 curve, bool isToken0Out) internal pure returns (string memory label_) {
        label_ = string.concat(
            CurvePresets.every()[curve].name, isToken0Out ? ", pushed token0 out" : ", pushed token1 out"
        );
    }

    function _distance(uint256 a, uint256 b) internal pure returns (uint256 d_) {
        d_ = a > b ? a - b : b - a;
    }

    function _gainPpm(uint256 back, uint256 paid) internal pure returns (int256 ppm_) {
        ppm_ = (int256(back) - int256(paid)) * 1e6 / int256(paid);
    }

    function _allowEveryStep() internal {
        (uint64 margin,, uint64 maTime) = _p().getRepegParams();
        factory.setRepegParams(margin, 0, maTime, _pairList());
    }

    function _openOnPreset(uint256 curve) internal {
        _openShape(Shape({ tier: 10_000, curve: curve, fee: STATIC_FEE, decimals0: 18, decimals1: 18 }));
        CurvePreset memory preset = CurvePresets.every()[curve];
        (uint64 ann, uint64 gamma,,,,) = _p().getCurveParams();
        assertEq(ann, preset.ann, string.concat(preset.name, ": the pool sits on the preset's A"));
        assertEq(gamma, preset.gamma, string.concat(preset.name, ": and on its gamma"));
        _allowEveryStep();
    }

    function _restingOrders(bool sellToken0) internal {
        wallsSellToken0 = sellToken0;
        delete wallTicks;
        for (uint256 i; i < 3; ++i) {
            int24 tick = _tickAway(sellToken0, i);
            (bool placed,) = _placeStrict(maker, sellToken0, _wallSize(sellToken0), tick, false);
            if (placed) wallTicks.push(tick);
        }
    }

    function _pushThenWait(bool isToken0Out) internal returns (bool ok_) {
        ok_ = _otherSwap(uint128(_reserveIn(isToken0Out) / 5), isToken0Out);
        _nextBlock(BLOCK_TIME);
        _restingOrders(!isToken0Out);
        _nextBlock(DRIFT_WAIT);
    }

    function _swapAs(address who, bool isToken0Out, uint256 amountIn) internal returns (bool ok_) {
        if (amountIn == 0 || amountIn > type(uint128).max) return false;
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(who, amountIn);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: who, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _donate(uint256 amount0, uint256 amount1) internal returns (bool ok_, bytes4 refusal_) {
        if (amount0 > type(uint128).max || amount1 > type(uint128).max) return (false, bytes4(0));
        token0.mint(donor, amount0);
        token1.mint(donor, amount1);
        vm.startPrank(donor);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try _p().repegDonate(uint128(amount0), uint128(amount1)) returns (bool) {
            ok_ = true;
        } catch (bytes memory reason) {
            if (reason.length >= 4) refusal_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _liquidate() internal {
        try _p().liquidate() { } catch { }
    }

    function _fundingDonation() internal view returns (bool found_, uint256 amount0_, uint256 amount1_) {
        NextStep memory n = _nextStep();
        if (!n.available) return (false, 0, 0);
        if (n.open) return (true, 1, 0);
        if (n.donation0 < type(uint128).max) return (true, n.donation0, 0);
        if (n.donation1 < type(uint128).max) return (true, 0, n.donation1);
    }

    function _fill(uint256 k, uint256 units) internal returns (bool ok_) {
        if (wallTicks.length == 0) return false;
        ok_ = _fillWall(wallsSellToken0, wallTicks[k % wallTicks.length], uint128(_unit(!wallsSellToken0) * units));
    }

    function _call(uint8 door, bool isToken0Out, bool first) internal returns (Call memory c_) {
        vm.recordLogs();
        if (door == DOOR_SWAP) {
            c_.ok = _swapAs(taker, !isToken0Out, _reserveIn(!isToken0Out) / 1000);
        } else if (door == DOOR_FILL_TICK) {
            c_.ok = _fill(1, 1000);
        } else if (first) {
            (bool found, uint256 amount0, uint256 amount1) = _fundingDonation();
            if (found) (c_.ok, c_.refusal) = _donate(amount0, amount1);
        } else {
            (uint256 r0, uint256 r1) = _p().getReserves();
            (c_.ok, c_.refusal) = _donate(r0 / 10, r1 / 10);
        }
        c_.steps = _recenterings(vm.getRecordedLogs());
    }

    function _onwardSwap(bool isToken0Out) internal returns (Call memory c_) {
        vm.recordLogs();
        c_.ok = _swapAs(taker, isToken0Out, _reserveIn(isToken0Out) / 100);
        c_.steps = _recenterings(vm.getRecordedLogs());
    }

    function _tinySwap(bool isToken0Out) internal returns (Call memory c_) {
        vm.recordLogs();
        c_.ok = _swapAs(taker, isToken0Out, _reserveIn(isToken0Out) / 10_000);
        c_.steps = _recenterings(vm.getRecordedLogs());
    }

    function _assertFirstCallRecentersOnce(uint8 door, bool isToken0Out, string memory what) internal {
        uint256 before = _scale();
        NextStep memory n = _nextStep();
        assertLt(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": the block starts with its step unspent"));
        Call memory c = _call(door, isToken0Out, true);
        assertTrue(c.ok, string.concat(what, ": the block's first call goes through"));
        assertEq(c.steps, 1, string.concat(what, ": the block's first call recenters once"));
        assertTrue(_scale() != before, string.concat(what, ": the step moves the center"));
        assertEq(_scale(), n.center, string.concat(what, ": onto the center the preview named"));
        assertEq(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": and dates the step to its block"));
        assertFalse(_nextStep().open, string.concat(what, ": the preview reads the block's step as spent"));
    }

    function _assertLaterCall(Call memory c, uint8 door, uint256 center, uint256 date, string memory what)
        internal
        view
    {
        assertEq(c.steps, 0, string.concat(what, ": no second recentering in the block"));
        assertEq(_scale(), center, string.concat(what, ": served on the center of the block's step"));
        assertEq(_stepDate(), date, string.concat(what, ": the step's date holds"));
        if (door == DOOR_DONATION) {
            assertFalse(c.ok, string.concat(what, ": the donation is refused"));
            assertEq(c.refusal, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, what);
        } else if (door == DOOR_SWAP) {
            assertTrue(c.ok, string.concat(what, ": goes through"));
        }
    }

    function _laterCallsKeepTheCenter(bool isToken0Out, string memory what) internal returns (uint256 calls_) {
        uint256 center = _scale();
        uint256 date = _stepDate();
        uint8[3] memory doors = [DOOR_SWAP, DOOR_FILL_TICK, DOOR_DONATION];
        for (uint256 k; k < 3; ++k) {
            if (doors[k] == DOOR_FILL_TICK && wallTicks.length < 2) continue;
            Call memory c = _call(doors[k], isToken0Out, false);
            _assertLaterCall(c, doors[k], center, date, string.concat(what, ", then a ", _doorName(doors[k])));
            if (c.ok || doors[k] == DOOR_DONATION) ++calls_;
        }
        _assertLaterCall(_onwardSwap(isToken0Out), DOOR_SWAP, center, date, string.concat(what, ", then a push"));
        ++calls_;
    }

    function _assertNoSecondStep(bool isToken0Out, string memory what) internal {
        uint256 snap = vm.snapshotState();
        _laterCallsKeepTheCenter(isToken0Out, what);
        vm.revertToStateAndDelete(snap);
    }

    function _aValidCallRecenters(bool isToken0Out, string memory what) internal returns (bool stepped_) {
        NextStep memory n = _nextStep();
        if (!n.available) return false;
        Call memory c;
        if (n.open) {
            c = _tinySwap(!isToken0Out);
        } else {
            (bool found, uint256 amount0, uint256 amount1) = _fundingDonation();
            if (!found) return false;
            vm.recordLogs();
            (c.ok,) = _donate(amount0, amount1);
            c.steps = _recenterings(vm.getRecordedLogs());
        }
        assertTrue(c.ok, string.concat(what, ": the valid call goes through"));
        assertEq(c.steps, 1, string.concat(what, ": the valid call recenters once"));
        assertEq(_scale(), n.center, string.concat(what, ": onto the center the preview named"));
        assertEq(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": and dates the step to its block"));
        stepped_ = true;
    }

    function _assertTheNextBlockRecentersAgain(bool isToken0Out, string memory what) internal {
        uint256 snap = vm.snapshotState();
        uint256 lastStep = _stepDate();
        _nextBlock(BLOCK_TIME);
        assertTrue(
            _aValidCallRecenters(isToken0Out, string.concat(what, ", next block")),
            string.concat(what, ": the next block recenters again")
        );
        assertGt(_stepDate(), lastStep, string.concat(what, ": the step's date moves to the next block"));
        _assertNoSecondStep(isToken0Out, string.concat(what, ", next block"));
        vm.revertToStateAndDelete(snap);
    }

    function _oneBlock(DoorTally memory t, uint8 firstDoor, bool isToken0Out, string memory what) internal {
        uint256 snap = vm.snapshotState();
        _assertFirstCallRecentersOnce(firstDoor, isToken0Out, what);
        t.laterCalls += _laterCallsKeepTheCenter(isToken0Out, what);
        _check(what);
        _assertTheNextBlockRecentersAgain(isToken0Out, what);
        ++t.nextBlocks;
        ++t.cases;
        vm.revertToStateAndDelete(snap);
    }

    function _everyDoorFirst(DoorTally memory t, uint256 curve) internal {
        for (uint256 d; d < 2; ++d) {
            uint256 root = vm.snapshotState();
            bool isToken0Out = d == 0;
            _openOnPreset(curve);
            string memory label = _presetLabel(curve, isToken0Out);
            assertTrue(_pushThenWait(isToken0Out), string.concat(label, ": the push lands"));
            assertEq(wallTicks.length, 3, string.concat(label, ": the resting orders are placed"));
            for (uint8 door; door < DOORS; ++door) {
                _oneBlock(t, door, isToken0Out, string.concat(label, ", a ", _doorName(door), " first"));
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _everyCurveEveryDoor() internal {
        DoorTally memory t;
        uint256 curves = CurvePresets.every().length;
        for (uint256 curve; curve < curves; ++curve) {
            _everyDoorFirst(t, curve);
        }
        assertEq(t.cases, curves * 2 * DOORS, "every curve, both tokens, each door first");
        assertEq(t.laterCalls, t.cases * 4, "four later calls in each block");
        assertEq(t.nextBlocks, t.cases, "the next block recentered again in every case");
    }

    function _borrowTightTry(bool isToken0, uint128 amount, int24 margin) internal returns (bool ok_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, isToken0 ? r1 : r0);
        BorrowParams memory params = _borrowParams(isToken0, amount, margin);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(params) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function borrowTight(bool isToken0, uint128 amount, int24 margin) external returns (bool ok_) {
        ok_ = _borrowTightTry(isToken0, amount, margin);
    }

    function _debt(bool isToken0) internal view returns (uint256 debt_) {
        debt_ = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _liquidationFallsDue(bool loanIsToken0) internal returns (bool due_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        if (!_borrowTightTry(loanIsToken0, uint128((loanIsToken0 ? r0 : r1) * 3 / 100), 2)) return false;
        if (!_otherSwap(uint128(_reserveIn(loanIsToken0) / 4), loanIsToken0)) return false;
        _nextBlock(600);
        uint256 snap = vm.snapshotState();
        uint256 debt = _debt(loanIsToken0);
        _liquidate();
        due_ = _debt(loanIsToken0) < debt;
        vm.revertToStateAndDelete(snap);
    }

    function _liquidationFirst(bool loanIsToken0, string memory what) internal returns (bool stepped_) {
        uint256 center = _scale();
        NextStep memory before = _nextStep();
        vm.recordLogs();
        _liquidate();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_recenterings(logs), 0, string.concat(what, ": the liquidation does not recenter"));
        assertGt(
            _countOf(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector),
            0,
            string.concat(what, ": it refreshed the curve's checkpoint")
        );
        assertEq(_oracleDate(), vm.getBlockTimestamp(), string.concat(what, ": it advanced the oracle"));
        assertLt(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": and left the block's step unspent"));
        assertEq(_scale(), center, string.concat(what, ": the center holds"));
        assertEq(_nextStep().center, before.center, string.concat(what, ": the step the preview named is still there"));
        stepped_ = _aValidCallRecenters(!loanIsToken0, string.concat(what, ", then a valid call"));
    }

    function _liquidationInsideTheSwap(bool loanIsToken0, string memory what) internal returns (bool stepped_) {
        NextStep memory before = _nextStep();
        vm.recordLogs();
        bool ok = _swapAs(taker, !loanIsToken0, _reserveIn(!loanIsToken0) / 10_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(ok, string.concat(what, ": the swap goes through"));
        assertGt(
            _countOf(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector),
            0,
            string.concat(what, ": its own liquidation ran first")
        );
        uint256 steps = _recenterings(logs);
        assertLe(steps, 1, string.concat(what, ": and recenters at most once"));
        if (steps == 1) {
            assertEq(_scale(), before.center, string.concat(what, ": onto the center the preview named"));
            assertEq(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": dated to its block"));
            return true;
        }
        stepped_ = _aValidCallRecenters(!loanIsToken0, string.concat(what, ", then a valid call"));
    }

    function _liquidationLeavesTheStep(bool loanIsToken0, bool insideTheSwap, string memory what)
        internal
        returns (bool stepped_)
    {
        uint256 snap = vm.snapshotState();
        uint256 debt = _debt(loanIsToken0);
        stepped_ = insideTheSwap ? _liquidationInsideTheSwap(loanIsToken0, what) : _liquidationFirst(loanIsToken0, what);
        assertLt(_debt(loanIsToken0), debt, string.concat(what, ": the loan was liquidated"));
        if (stepped_) _assertNoSecondStep(!loanIsToken0, what);
        _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _liquidationsOn() internal returns (uint256 due_, uint256 stepped_) {
        uint256 curves = CurvePresets.every().length;
        for (uint256 curve; curve < curves; ++curve) {
            for (uint256 side; side < 2; ++side) {
                uint256 root = vm.snapshotState();
                bool loanIsToken0 = side == 0;
                _openOnPreset(curve);
                string memory what = string.concat(
                    CurvePresets.every()[curve].name, loanIsToken0 ? ", token0 loan due" : ", token1 loan due"
                );
                if (_liquidationFallsDue(loanIsToken0)) {
                    due_ += 2;
                    if (_liquidationLeavesTheStep(loanIsToken0, false, string.concat(what, ", liquidated first"))) {
                        ++stepped_;
                    }
                    if (_liquidationLeavesTheStep(loanIsToken0, true, string.concat(what, ", liquidated by a swap"))) {
                        ++stepped_;
                    }
                }
                vm.revertToStateAndDelete(root);
            }
        }
    }

    function _aTinySwapIsRefusedNextSecond() internal returns (bool refused_) {
        uint256 snap = vm.snapshotState();
        _nextBlock(1);
        Call memory c = _tinySwap(true);
        refused_ = c.ok && c.steps == 0;
        vm.revertToStateAndDelete(snap);
    }

    function _profitMarginAtTheEdge() internal returns (bool reached_) {
        if (_aTinySwapIsRefusedNextSecond()) return true;
        (uint64 margin, uint64 step, uint64 maTime) = _p().getRepegParams();
        uint256 lo = margin;
        uint256 hi = 1e18 - 1;
        factory.setRepegParams(uint64(hi), step, maTime, _pairList());
        if (!_aTinySwapIsRefusedNextSecond()) return false;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            factory.setRepegParams(uint64(mid), step, maTime, _pairList());
            if (_aTinySwapIsRefusedNextSecond()) hi = mid;
            else lo = mid;
        }
        factory.setRepegParams(uint64(hi), step, maTime, _pairList());
        reached_ = true;
    }

    function _aSwapThatRecenters() internal returns (bool found_, bool isToken0Out_, uint256 amountIn_) {
        for (uint256 d; d < 2; ++d) {
            bool isToken0Out = d == 0;
            uint256 cap = _reserveIn(isToken0Out) / 2;
            for (uint256 amountIn = _reserveIn(isToken0Out) / 1000; amountIn <= cap; amountIn *= 2) {
                uint256 snap = vm.snapshotState();
                vm.recordLogs();
                bool ok = _swapAs(taker, isToken0Out, amountIn);
                bool stepped = ok && _recenterings(vm.getRecordedLogs()) == 1;
                vm.revertToStateAndDelete(snap);
                if (stepped) return (true, isToken0Out, amountIn);
            }
        }
    }

    function _refusedFirstSwapLeavesTheStep(bool isToken0Out, string memory what) internal returns (bool ran_) {
        NextStep memory n = _nextStep();
        if (!n.available || n.open) return false;
        (bool found, bool laterIsToken0Out, uint256 laterIn) = _aSwapThatRecenters();
        assertTrue(found, string.concat(what, ": a larger swap of the block passes the profit condition"));
        uint256 center = _scale();
        Call memory first = _tinySwap(true);
        assertTrue(first.ok, string.concat(what, ": the first swap goes through"));
        assertEq(first.steps, 0, string.concat(what, ": the profit condition refuses its recentering"));
        assertEq(_oracleDate(), vm.getBlockTimestamp(), string.concat(what, ": it advanced the oracle"));
        assertLt(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": and left the block's step unspent"));
        assertEq(_scale(), center, string.concat(what, ": the center holds"));
        vm.recordLogs();
        assertTrue(_swapAs(taker, laterIsToken0Out, laterIn), string.concat(what, ": the later swap goes through"));
        assertEq(_recenterings(vm.getRecordedLogs()), 1, string.concat(what, ": the later swap recenters once"));
        assertEq(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": and dates the step to its block"));
        _assertNoSecondStep(isToken0Out, what);
        _check(what);
        ran_ = true;
    }

    function _refusalsOn() internal returns (uint256 ran_) {
        uint256 curves = CurvePresets.every().length;
        for (uint256 curve; curve < curves; ++curve) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                bool isToken0Out = d == 0;
                _openOnPreset(curve);
                string memory what =
                    string.concat(_presetLabel(curve, isToken0Out), ", first swap refused by the profit");
                if (_pushThenWait(isToken0Out) && _profitMarginAtTheEdge()) {
                    _nextBlock(1);
                    if (_refusedFirstSwapLeavesTheStep(isToken0Out, what)) ++ran_;
                }
                vm.revertToStateAndDelete(root);
            }
        }
    }

    function _forcedPastTheProfitCondition(bool isToken0Out, string memory what) internal {
        (uint64 margin, uint64 step, uint64 maTime) = _p().getRepegParams();
        factory.setRepegParams(uint64(1e18 - 1), step, maTime, _pairList());
        NextStep memory n = _nextStep();
        assertTrue(n.available, string.concat(what, ": a step toward the oracle is available"));
        assertFalse(n.open, string.concat(what, ": the profit condition refuses it"));
        uint256 snap = vm.snapshotState();
        assertEq(_tinySwap(!isToken0Out).steps, 0, string.concat(what, ": a swap does not recenter"));
        vm.revertToStateAndDelete(snap);
        vm.recordLogs();
        bool forced = factory.forceRepeg(_pairList())[0];
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(forced, string.concat(what, ": forceRepeg commits past the profit condition"));
        assertEq(_countOf(logs, IUniPoolPairCore.RepegForced.selector), 1, string.concat(what, ": one forced step"));
        assertEq(_scale(), n.center, string.concat(what, ": onto the center the preview named"));
        assertEq(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": forceRepeg writes the step's date"));
        factory.setRepegParams(margin, step, maTime, _pairList());
        assertEq(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": a settings change keeps the date"));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRecenteringTest is HumanSpecRecenteringFixture {
    int256 internal constant TOLERANCE_PPM = 10;

    struct WayBack {
        uint256 paid;
        uint256 back;
        uint256 steps;
    }

    function test_recentering_eachDoorFirst_recentersOnce_laterCallsOnTheSameCenter_everyCurveBothTokens_curveModel()
        public
    {
        _everyCurveEveryDoor();
    }

    function test_recentering_blockAfterBlock_eachBlockRecentersOnce_theCenterWalksTowardTheOracle_bothTokens() public {
        for (uint256 d; d < 2; ++d) {
            uint256 root = vm.snapshotState();
            bool isToken0Out = d == 0;
            _openOnPreset(4);
            string memory label = _presetLabel(4, isToken0Out);
            assertTrue(_pushThenWait(isToken0Out), string.concat(label, ": the push lands"));
            uint256 stepped;
            for (uint256 b; b < 6; ++b) {
                if (b != 0) _nextBlock(BLOCK_TIME);
                string memory what = string.concat(label, ", block ", vm.toString(b + 1));
                uint256 before = _scale();
                if (!_aValidCallRecenters(isToken0Out, what)) break;
                assertLt(
                    _distance(_scale(), _oracle()),
                    _distance(before, _oracle()),
                    string.concat(what, ": the center moves toward the oracle")
                );
                _assertNoSecondStep(isToken0Out, what);
                ++stepped;
            }
            assertGe(stepped, 3, string.concat(label, ": several blocks in a row recentered, once each"));
            vm.revertToStateAndDelete(root);
        }
    }

    function test_recentering_aLiquidationSpendsNoStep_aLaterCallOfItsBlockRecentersOnce_everyCurveCurveModel() public {
        (uint256 due, uint256 stepped) = _liquidationsOn();
        console2.log("RECENTER-LIQUIDATIONS|", due, stepped);
        assertGe(due, 2 * CurvePresets.every().length, "a loan fell due on the curves, both loan sides");
        assertEq(stepped, due, "a later call of the liquidation's block recentered, once, in every case");
    }

    function test_recentering_aFirstSwapRefusedByTheProfitCondition_spendsNoStep_aLaterSwapRecenters_curveModel()
        public
    {
        assertEq(_refusalsOn(), 2 * CurvePresets.every().length, "every curve, both tokens");
    }

    function test_recentering_forceRepeg_pastTheProfitCondition_writesTheStepDate_noLaterCallRecenters_everyCurve()
        public
    {
        uint256 ran;
        uint256 curves = CurvePresets.every().length;
        for (uint256 curve; curve < curves; ++curve) {
            for (uint256 k; k < 2; ++k) {
                uint256 root = vm.snapshotState();
                bool isToken0Out = k == 0;
                _openOnPreset(curve);
                string memory what = string.concat(_presetLabel(curve, isToken0Out), ", forced");
                assertTrue(_pushThenWait(isToken0Out), string.concat(what, ": the push lands"));
                _forcedPastTheProfitCondition(isToken0Out, what);
                _assertNoSecondStep(isToken0Out, what);
                _check(what);
                _assertTheNextBlockRecentersAgain(isToken0Out, what);
                ++ran;
                vm.revertToStateAndDelete(root);
            }
        }
        assertEq(ran, curves * 2, "every curve, both tokens");
    }

    function _adminStepsAgain(uint256 curve, bool isToken0Out) internal {
        uint256 root = vm.snapshotState();
        _openOnPreset(curve);
        string memory what = _presetLabel(curve, isToken0Out);
        assertTrue(_pushThenWait(isToken0Out), string.concat(what, ": the push lands"));
        _assertFirstCallRecentersOnce(DOOR_SWAP, isToken0Out, what);
        uint256 afterTheSwap = _scale();
        NextStep memory n = _nextStep();
        assertTrue(n.available, string.concat(what, ": a step toward the oracle is still left"));
        vm.recordLogs();
        assertTrue(
            factory.forceRepeg(_pairList())[0],
            string.concat(what, ": the admin's forceRepeg steps again after the block's step")
        );
        assertEq(_countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegForced.selector), 1, what);
        assertTrue(_scale() != afterTheSwap, string.concat(what, ": the admin's second step moves the center"));
        assertEq(_scale(), n.center, string.concat(what, ": onto the center the preview named"));
        assertEq(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": the step's date stays the block's"));
        _assertNoSecondStep(isToken0Out, string.concat(what, ", after the admin's step"));
        _check(what);
        vm.revertToStateAndDelete(root);
    }

    function test_recentering_adminForceRepeg_mayStepAgainAfterTheBlocksStep_nothingElseOfTheBlockStepsAfterIt_everyCurve()
        public
    {
        uint256 curves = CurvePresets.every().length;
        for (uint256 k; k < curves * 2; ++k) {
            _adminStepsAgain(k / 2, k % 2 == 0);
        }
    }

    function _initParams(uint64 maTime) internal view returns (InitPairParams memory params_) {
        params_ = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(factory)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: 10_000
        });
        params_.config.curve.maTime = maTime;
    }

    function _createdWith(uint64 maTime, bool expectRefusal) internal returns (IUniPoolPair created_) {
        (MockERC20Flex a, MockERC20Flex b) = _orderedTokens(18, 18);
        a.mint(owner, 2_000_000e18);
        b.mint(owner, 1_000_000e18);
        a.approve(address(factory), type(uint256).max);
        b.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.maTime = maTime;
        if (expectRefusal) {
            vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);
            factory.createPairWithConfig(address(a), address(b), 10_000, 2_000_000e18, 1_000_000e18, lp, config);
            return created_;
        }
        (created_,) =
            factory.createPairWithConfig(address(a), address(b), 10_000, 2_000_000e18, 1_000_000e18, lp, config);
    }

    function _maTimeOf(IUniPoolPair p) internal view returns (uint256 maTime_) {
        (,, maTime_) = p.getRepegParams();
    }

    function test_recentering_maTime_aboveSevenDaysRefusedByEveryWriter_sevenDaysExactlyAccepted() public {
        uint64 cap = uint64(FactoryConstants.MAX_MA_TIME);
        assertEq(cap, 7 days, "the cap is seven days");
        uint64[4] memory above = [cap + 1, type(uint48).max, uint64(type(uint48).max) + 1, type(uint64).max];
        (uint64 margin, uint64 step,) = _p().getRepegParams();
        factory.setRepegParams(margin, step, cap, _pairList());
        assertEq(_maTimeOf(_p()), cap, "the factory's setter stores seven days");
        vm.prank(address(factory));
        pair.setRepegParams(margin, step, cap - 1);
        assertEq(_maTimeOf(_p()), cap - 1, "the pair's setter stores its value");
        vm.prank(address(factory));
        pair.setRepegParams(margin, step, cap);
        assertEq(_maTimeOf(_p()), cap, "the pair's setter stores seven days");
        IUniPoolPair initialized = IUniPoolPair(
            address(
                deployBeaconProxy(
                    factory.getPairBeacon(), abi.encodeCall(IUniPoolPairCore.initialize, (_initParams(cap)))
                )
            )
        );
        assertEq(_maTimeOf(initialized), cap, "initialize stores seven days");
        assertEq(_maTimeOf(_createdWith(cap, false)), cap, "the factory's creation stores seven days");
        for (uint256 i; i < above.length; ++i) {
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
            factory.setRepegParams(margin, step, above[i], _pairList());
            vm.prank(address(factory));
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
            pair.setRepegParams(margin, step, above[i]);
            InitPairParams memory params = _initParams(above[i]);
            address beacon = factory.getPairBeacon();
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
            deployBeaconProxy(beacon, abi.encodeCall(IUniPoolPairCore.initialize, (params)));
            _createdWith(above[i], true);
        }
        assertEq(_maTimeOf(_p()), cap, "no refused value reached the pool");
        assertTrue(_swapAs(taker, true, _reserveIn(true) / 1000), "the pool still trades at seven days");
    }

    function _randomCall(uint256 r) internal {
        uint256 kind = r % 6;
        bool isToken0Out = (r >> 8) % 2 == 0;
        if (kind < 2) {
            _swapAs(taker, isToken0Out, _reserveIn(isToken0Out) * (1 + (r >> 16) % 300) / 10_000);
        } else if (kind == 2) {
            _fill(r >> 16, 1 + (r >> 24) % 2000);
        } else if (kind == 3) {
            (bool found, uint256 amount0, uint256 amount1) = _fundingDonation();
            if (!found || (r >> 16) % 3 == 0) {
                (uint256 r0, uint256 r1) = _p().getReserves();
                (amount0, amount1) =
                    isToken0Out ? (r0 * (1 + (r >> 24) % 100) / 1000, uint256(0)) : (uint256(0), r1 / 100);
            }
            _donate(amount0, amount1);
        } else if (kind == 4) {
            _liquidate();
        } else {
            try _p().updateState() { } catch { }
        }
    }

    function _randomBlock(uint256 seed, uint256 salt, string memory what) internal returns (uint256 steps_) {
        uint256 calls = 2 + _mix(seed, salt) % 6;
        uint256 center;
        assertLt(_stepDate(), vm.getBlockTimestamp(), string.concat(what, ": the block starts with its step unspent"));
        for (uint256 i; i < calls; ++i) {
            uint256 before = _scale();
            vm.recordLogs();
            _randomCall(_mix(seed, salt + 1 + i));
            uint256 n = _recenterings(vm.getRecordedLogs());
            if (steps_ != 0) {
                assertEq(n, 0, string.concat(what, ": no second recentering in the block"));
                assertEq(_scale(), center, string.concat(what, ": a later call is served on the center of the step"));
            } else if (n == 0) {
                assertEq(_scale(), before, string.concat(what, ": a call that does not recenter leaves the center"));
            }
            steps_ += n;
            if (n != 0) center = _scale();
            assertEq(
                _stepDate() == vm.getBlockTimestamp(),
                steps_ != 0,
                string.concat(what, ": the step's date is the block's iff the block recentered")
            );
        }
        _check(what);
    }

    function testFuzz_recentering_aBlockOfRandomCalls_recentersAtMostOnce_laterCallsOnTheSameCenter(uint256 seed)
        public
    {
        Shape memory s = _seededShape(seed);
        _openShape(s);
        _allowEveryStep();
        bool isToken0Out = _mix(seed, 1) % 2 == 0;
        uint256[4] memory shares = [uint256(5), 10, 20, 50];
        uint256[4] memory waits = [uint256(BLOCK_TIME), 120, DRIFT_WAIT, 900];
        _otherSwap(uint128(_reserveIn(isToken0Out) / shares[_mix(seed, 2) % 4]), isToken0Out);
        _nextBlock(BLOCK_TIME);
        _restingOrders(_mix(seed, 3) % 2 == 0);
        _nextBlock(waits[_mix(seed, 4) % 4]);
        string memory what = _shapeName(s);
        _randomBlock(seed, 10, string.concat(what, ", first block"));
        _nextBlock(1 + _mix(seed, 5) % 600);
        _randomBlock(seed, 30, string.concat(what, ", next block"));
    }

    function _wayBackInOneBlock(bool isToken0Out, uint256 paid, uint256 wait, uint256 pieces)
        internal
        returns (WayBack memory w_)
    {
        uint256 snap = vm.snapshotState();
        w_.paid = paid;
        _tokenIn(isToken0Out).mint(address(attacker), paid);
        (bool pushed, uint256 there) = _pieces(attacker, isToken0Out, paid, 1, false);
        assertTrue(pushed, "the push lands");
        _nextBlock(wait);
        vm.recordLogs();
        bool ok;
        (ok, w_.back) = _pieces(attacker, !isToken0Out, there, pieces, false);
        w_.steps = _recenterings(vm.getRecordedLogs());
        assertTrue(ok, "the way back lands");
        _check("way back in one block");
        vm.revertToStateAndDelete(snap);
    }

    function _assertGain(WayBack memory w, int256 pinnedPpm, string memory what) internal pure {
        int256 gain = _gainPpm(w.back, w.paid);
        assertApproxEqAbs(
            gain,
            pinnedPpm,
            uint256(TOLERANCE_PPM),
            string.concat(
                what,
                ": paid ",
                _units(w.paid, 1e18),
                ", came back with ",
                _units(w.back, 1e18),
                " (gain in millionths of the stake)"
            )
        );
    }

    function _measureBaseCase(bool isToken0Out, int256[3] memory pinnedPpm) internal {
        uint256[3] memory pieces = [uint256(1), 5, 20];
        uint256 paid = _reserveIn(isToken0Out) / 5;
        for (uint256 i; i < 3; ++i) {
            string memory what = string.concat(
                "base case, ", _dirName(isToken0Out), ", way back in ", vm.toString(pieces[i]), " pieces in one block"
            );
            WayBack memory w = _wayBackInOneBlock(isToken0Out, paid, DRIFT_WAIT, pieces[i]);
            console2.log(string.concat("BASE|", what), w.paid, w.back);
            console2.logInt(_gainPpm(w.back, w.paid));
            assertEq(w.steps, 1, string.concat(what, ": the way back's block recenters once"));
            _assertGain(w, pinnedPpm[i], what);
        }
    }

    function test_recentering_baseCase_wayBackInOneBlock_oneSwapLoses_fiveAndTwentyPiecesGainOnlyTheBlocksStep()
        public
    {
        _openQuietPool(4, 500, RECENTERING_AS_CREATED);
        _measureBaseCase(true, [int256(-980), 1075, 1327]);
        _measureBaseCase(false, [int256(-961), 2932, 3245]);
    }

    function _restedPoolPieces(uint256 pieces) internal returns (WayBack memory w_) {
        uint256 snap = vm.snapshotState();
        w_.paid = _reserveIn(true) / 100;
        _tokenIn(true).mint(address(attacker), w_.paid);
        vm.recordLogs();
        bool ok;
        (ok, w_.back) = _pieces(attacker, true, w_.paid, pieces, false);
        w_.steps = _recenterings(vm.getRecordedLogs());
        assertTrue(ok, "every piece lands");
        _check("pieces in one block");
        vm.revertToStateAndDelete(snap);
    }

    function test_recentering_restedPoolOnTheSteepestCurve_twentyPiecesInOneBlock_receiveOneStepMoreThanOneSwap()
        public
    {
        assertTrue(_stage(RECENTERING, 2, true), "the pool is staged");
        WayBack memory one = _restedPoolPieces(1);
        WayBack memory twenty = _restedPoolPieces(20);
        console2.log("RESTED|one swap", one.back, one.steps);
        console2.log("RESTED|twenty pieces", twenty.back, twenty.steps);
        console2.logInt(_gainPpm(twenty.back, one.back));
        assertEq(one.steps, 1, "one swap: the block recenters once, after the swap is served");
        assertEq(
            twenty.steps, 1, "twenty pieces: the block recenters once, the later pieces are served on the new center"
        );
        assertApproxEqAbs(
            _gainPpm(twenty.back, one.back),
            596,
            uint256(TOLERANCE_PPM),
            string.concat(
                "one swap receives ",
                _units(one.back, 1e18),
                ", twenty pieces of the same total in the same block receive ",
                _units(twenty.back, 1e18)
            )
        );
    }

    function _guideWayBack(Plan memory p) internal returns (WayBack memory w_) {
        uint256 market = pair.spotWad();
        Outing memory a;
        _pushes(p, a);
        assertGt(a.paid, 0, "the push lands");
        _waitWithArbitrage(p.wait, p.arbitrageFrom, market);
        vm.recordLogs();
        bool ok;
        (ok, w_.back) = _pieces(attacker, !p.isToken0Out, a.there, p.piecesBack, false);
        w_.steps = _recenterings(vm.getRecordedLogs());
        assertTrue(ok, "the way back lands");
        _check("round trip at the guide's settings");
        w_.paid = a.paid;
    }

    function _measureGuide(Plan memory p, int256[2] memory pinnedPpm, string memory what) internal {
        uint256[2] memory pieces = [uint256(1), p.piecesBack];
        WayBack[2] memory w;
        for (uint256 i; i < 2; ++i) {
            uint256 snap = vm.snapshotState();
            p.piecesBack = pieces[i];
            w[i] = _guideWayBack(p);
            console2.log(string.concat("GUIDE|", what, ", pieces"), pieces[i], w[i].paid, w[i].back);
            console2.logInt(_gainPpm(w[i].back, w[i].paid));
            vm.revertToStateAndDelete(snap);
        }
        for (uint256 i; i < 2; ++i) {
            string memory story = string.concat(what, ", way back in ", vm.toString(pieces[i]), " pieces in one block");
            assertEq(w[i].steps, 1, string.concat(story, ": the way back's block recenters once"));
            assertLt(w[i].back, w[i].paid, string.concat(story, ": returns less than the push paid"));
            _assertGain(w[i], pinnedPpm[i], story);
        }
    }

    function test_recentering_guideSettings_majorPairOnTheDefaultCurve_wayBackInTwentyPiecesInOneBlock_returnsLess()
        public
    {
        Market memory k = _guideMarket(MAJOR, HIGH_A + HIGH_GAMMA);
        _openMarket(k);
        _liveUntil(LIVED);
        _measureGuide(_guidePlan(8, k), [int256(-4849), -1726], "major pair, A 100, a fifth of the reserve pushed");
    }

    function test_recentering_guideSettings_majorPairOnASteepCurve_smallPush_wayBackInTwentyPiecesInOneBlock_returnsLess()
        public
    {
        Market memory k = _guideMarket(MAJOR, 0);
        _openMarket(k);
        _liveUntil(LIVED);
        Plan memory p = _guidePlan(13, k);
        p.pushBps = 200;
        _measureGuide(p, [int256(-4914), -4002], "major pair, A 10, two per cent of the reserve pushed");
    }

    function test_recentering_guideSettings_newMajorPair_wayBackInTwentyPiecesInOneBlockThenMarketCorrection_lpWealthEndsAboveItsStart()
        public
    {
        Market memory k = _guideMarket(MAJOR, HIGH_A + HIGH_GAMMA + SLOW_BAND);
        _openMarket(k);
        uint256 market = pair.spotWad();
        Ledger memory before = _ledger(market);
        WayBack memory w = _guideWayBack(_guidePlan(13, k));
        Ledger memory attacked = _ledger(market);
        _marketCorrects(market);
        _check("new pair after the market corrects");
        Ledger memory corrected = _ledger(market);
        console2.log("NEWPAIR|paid back", w.paid, w.back);
        console2.log("NEWPAIR|steps arbitrage", w.steps, arbitrageGain);
        console2.log("NEWPAIR|wealth", before.wealth, attacked.wealth, corrected.wealth);
        console2.logInt(_gainPpm(w.back, w.paid));
        console2.logInt(_gainPpm(corrected.wealth, before.wealth));
        assertGe(corrected.wealth, before.wealth, "the LP reserves at the market price end no lower than they started");
        assertEq(w.steps, 1, "the way back's block recenters once");
        assertApproxEqAbs(
            _gainPpm(w.back, w.paid), -2949, uint256(TOLERANCE_PPM), "the round trip returns what was measured"
        );
        assertApproxEqAbs(
            _gainPpm(corrected.wealth, before.wealth),
            173,
            uint256(TOLERANCE_PPM),
            "the LP reserves at the market price end where they were measured"
        );
    }
}

contract HumanSpecRecenteringInvariantHandler {
    HumanSpecRecenteringInvariantBase internal immutable SUITE;

    constructor(HumanSpecRecenteringInvariantBase suite) {
        SUITE = suite;
    }

    function swap(uint256 seed) external {
        SUITE.actSwap(seed);
    }

    function fillTick(uint256 seed) external {
        SUITE.actFillTick(seed);
    }

    function donate(uint256 seed) external {
        SUITE.actDonate(seed);
    }

    function borrow(uint256 seed) external {
        SUITE.actBorrow(seed);
    }

    function liquidate() external {
        SUITE.actLiquidate();
    }

    function nextBlock(uint256 seed) external {
        SUITE.actNextBlock(seed);
    }
}

abstract contract HumanSpecRecenteringInvariantBase is HumanSpecRecenteringFixture {
    HumanSpecRecenteringInvariantHandler internal handler;
    uint256 public callsSeen;
    uint256 public stepsSeen;
    uint256 public mostStepsInABlock;
    uint256 public centerMovesAfterTheStep;
    uint256 internal blockSeen;
    uint256 internal stepsInBlock;
    uint256 internal centerOfTheStep;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public override {
        super.setUp();
        _openShape(_invariantShape());
        _allowEveryStep();
        _restingOrders(true);
        handler = new HumanSpecRecenteringInvariantHandler(this);
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = HumanSpecRecenteringInvariantHandler.swap.selector;
        selectors[1] = HumanSpecRecenteringInvariantHandler.swap.selector;
        selectors[2] = HumanSpecRecenteringInvariantHandler.fillTick.selector;
        selectors[3] = HumanSpecRecenteringInvariantHandler.donate.selector;
        selectors[4] = HumanSpecRecenteringInvariantHandler.borrow.selector;
        selectors[5] = HumanSpecRecenteringInvariantHandler.liquidate.selector;
        selectors[6] = HumanSpecRecenteringInvariantHandler.nextBlock.selector;
        selectors[7] = HumanSpecRecenteringInvariantHandler.nextBlock.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function _track(Vm.Log[] memory logs) internal {
        ++callsSeen;
        if (vm.getBlockTimestamp() != blockSeen) (blockSeen, stepsInBlock) = (vm.getBlockTimestamp(), 0);
        if (stepsInBlock != 0 && _scale() != centerOfTheStep) ++centerMovesAfterTheStep;
        uint256 n = _recenterings(logs);
        stepsInBlock += n;
        stepsSeen += n;
        if (n != 0) centerOfTheStep = _scale();
        if (stepsInBlock > mostStepsInABlock) mostStepsInABlock = stepsInBlock;
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        vm.recordLogs();
        _swapAs(taker, isToken0Out, _reserveIn(isToken0Out) * (1 + (seed >> 8) % 1000) / 10_000);
        _track(vm.getRecordedLogs());
    }

    function actFillTick(uint256 seed) external {
        vm.recordLogs();
        _fill(seed, 1 + (seed >> 8) % 200);
        _track(vm.getRecordedLogs());
    }

    function actDonate(uint256 seed) external {
        bool found;
        uint256 amount0;
        uint256 amount1;
        if (seed % 2 == 0) (found, amount0, amount1) = _fundingDonation();
        if (!found) {
            (uint256 r0, uint256 r1) = _p().getReserves();
            uint256 share = 1 + (seed >> 8) % 100;
            (amount0, amount1) = seed % 4 == 1 ? (r0 * share / 1000, uint256(0)) : (uint256(0), r1 * share / 1000);
        }
        vm.recordLogs();
        _donate(amount0, amount1);
        _track(vm.getRecordedLogs());
    }

    function actBorrow(uint256 seed) external {
        (uint256 r0, uint256 r1) = _p().getReserves();
        bool isToken0 = seed % 2 == 0;
        uint128 amount = uint128((isToken0 ? r0 : r1) * (1 + (seed >> 8) % 30) / 1000);
        vm.recordLogs();
        try this.borrowTight(isToken0, amount, int24(int256(1 + (seed >> 16) % 4))) returns (bool) { } catch { }
        _track(vm.getRecordedLogs());
    }

    function actLiquidate() external {
        vm.recordLogs();
        _liquidate();
        _track(vm.getRecordedLogs());
    }

    function actNextBlock(uint256 seed) external {
        _nextBlock(1 + seed % 600);
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_neverTwoRecenteringStepsInOneBlock() public view {
        assertLe(mostStepsInABlock, 1, "two recentering steps in one block");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_afterTheBlocksStep_itsLaterCallsAreServedOnTheSameCenter() public view {
        assertEq(centerMovesAfterTheStep, 0, "the center moved after the block's step");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_thePoolIsNeverShort() public {
        _check("invariant");
    }

    function afterInvariant() public view {
        console2.log("RECENTER-CALLS|", callsSeen);
        console2.log("RECENTER-STEPS|", stepsSeen);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRecenteringInvariantDefaultCurve is HumanSpecRecenteringInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRecenteringInvariantSteepCurve is HumanSpecRecenteringInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 8, fee: STATIC_FEE, decimals0: 6, decimals1: 18 });
    }
}

