// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Action, LiquidationResult, LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_A, MAX_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { deployUniPoolCapacityModelCurve } from "../utils/DeployArtifact.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import {
    BatchCell,
    BatchOutcome,
    UniPoolPairBatchSettledPreambleFixture
} from "./UniPoolPairBatchSettledPreambleFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

abstract contract UniPoolPairBatchSettledPreambleActions is UniPoolPairBatchSettledPreambleFixture {
    function _mixedOf(LoanId[] memory ids) internal view returns (Action[] memory actions_) {
        actions_ = new Action[](8);
        actions_[0] = _repayPart(ids[0], 0, false);
        actions_[1] = _toggle(ids[1]);
        actions_[2] = _repayPart(ids[2], 1, false);
        actions_[3] = _transfer(ids[3], address(receiver));
        actions_[4] = _repayPart(ids[1], 0, false);
        actions_[5] = _move(ids[4], pair.getLoan(ids[4]).tick + 2);
        actions_[6] = _repayPart(ids[5], 0, false);
        LoanId[] memory two = new LoanId[](2);
        (two[0], two[1]) = (ids[6], ids[7]);
        actions_[7] = _toggles(two, false);
    }

    function _receiverActions() internal view returns (bytes[] memory acts_) {
        acts_ = new bytes[](6);
        acts_[0] = abi.encodeCall(IUniPoolFactory.pause, (PairConstants.PAUSE_REPAY, _pairs()));
        acts_[1] = abi.encodeCall(IUniPoolFactory.setInterestRates, (_params(90_000), _side(false)));
        acts_[2] = abi.encodeCall(IUniPoolFactory.setTickBuffer, (pair.getTickBuffer() + 2, _pairs()));
        acts_[3] = abi.encodeCall(IUniPoolPairCore.flashLoan, (address(token1), 1000, ""));
        acts_[4] = abi.encodeCall(IUniPoolPairCore.invalidateNonces, (0, 1));
        acts_[5] = abi.encodeCall(
            IUniPoolPairCore.executeFor, (address(this), _delegation(new Action[](0)), "", new bytes[](0))
        );
    }

    function _curatedCalls()
        internal
        returns (address[] memory targets_, address[] memory callers_, bytes[] memory data_)
    {
        IUniPoolPair[] memory pairs = _pairs();
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        uint64 futureAnn = ann * 2 <= MAX_A ? ann * 2 : ann / 2;
        uint64 futureGamma = gamma * 2 <= MAX_GAMMA ? gamma * 2 : gamma / 2;
        data_ = new bytes[](24);
        data_[0] = abi.encodeCall(IUniPoolFactory.setTickBuffer, (pair.getTickBuffer() + 3, pairs));
        data_[1] = abi.encodeCall(IUniPoolFactory.setInterestRates, (_params(90_000), _side(true)));
        data_[2] = abi.encodeCall(
            IUniPoolFactory.rampAGamma, (futureAnn, futureGamma, uint64(vm.getBlockTimestamp() + 2 days), pairs)
        );
        data_[3] = abi.encodeCall(IUniPoolFactory.stopRampAGamma, (pairs));
        data_[4] = abi.encodeCall(IUniPoolFactory.setPriceDecay, (600, pairs));
        data_[5] = abi.encodeCall(IUniPoolFactory.setMinTokenAmount, (true, _usualAmount(true), pairs));
        data_[6] = abi.encodeCall(IUniPoolFactory.setLiquidationPenaltyBps, (3000, pairs));
        data_[7] = abi.encodeCall(IUniPoolPairCore.flashLoan, (address(token0), _usualAmount(true), ""));
        data_[8] = abi.encodeCall(IUniPoolFactory.setMaxBorrowPerTickAndRange, (1000, 1000, pairs));
        data_[9] = abi.encodeCall(IUniPoolFactory.setRepegParams, (1e15, 1e16, 3600, pairs));
        data_[10] = abi.encodeCall(IUniPoolFactory.setBorrowLimitBps, (5000, pairs));
        data_[11] = abi.encodeCall(IUniPoolFactory.setTickRangeSize, (1, pairs));
        data_[12] =
            abi.encodeCall(IUniPoolFactory.setCapacityModel, (address(deployUniPoolCapacityModelCurve()), pairs));
        data_[13] = abi.encodeCall(IUniPoolFactory.setLendFactor, (0, _side(false)));
        data_[14] = abi.encodeCall(IUniPoolFactory.setLendBorrowBps, (0, pairs));
        data_[15] = abi.encodeCall(IUniPoolFactory.setUtilizationFee, (20_000, 12_000, pairs));
        data_[16] = abi.encodeCall(IUniPoolFactory.setProtocolLoanFeePips, (10_000, _side(true)));
        data_[17] = abi.encodeCall(IUniPoolFactory.forceRepeg, (pairs));
        data_[18] = abi.encodeCall(IUniPoolFactory.skimSurplus, (pair, true, address(this), 1));
        data_[19] = abi.encodeCall(IUniPoolPairCore.invalidateNonces, (0, type(uint256).max));
        data_[20] = abi.encodeCall(IUniPoolPairCore.setPaused, (PairConstants.PAUSE_REPAY, true));
        data_[21] = abi.encodeCall(IUniPoolPairCore.setTickBuffer, (0));
        data_[22] = abi.encodeCall(IUniPoolPairCore.updateState, ());
        data_[23] = abi.encodeWithSignature("transfer(address,uint256)", address(pair), _usualAmount(false));
        targets_ = new address[](24);
        callers_ = new address[](24);
        for (uint256 i; i < 24; ++i) {
            targets_[i] = i == 7 || i == 19 || i == 22 ? address(pair) : address(factory);
            callers_[i] = address(this);
        }
        (targets_[20], callers_[20]) = (address(pair), address(factory));
        (targets_[21], callers_[21]) = (address(pair), address(factory));
        targets_[23] = address(token1);
    }

    function _assertNothingDue(string memory what) internal {
        uint256 snap = vm.snapshotState();
        LiquidationResult memory r = pair.liquidate(type(uint256).max);
        vm.revertToState(snap);
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, 0, _label(string.concat(what, ": no tick due")));
        assertFalse(r.parked0 || r.parked1, _label(string.concat(what, ": nothing parked")));
    }

    function _walk(uint256 seed, uint256 steps) internal {
        _scenario(string.concat("walk ", vm.toString(seed)));
        _cutDriftStart();
        for (uint256 j; j < 6; ++j) {
            _randomBorrow();
        }
        _cutDriftCheck(_label("walk seed loans"));
        for (uint256 i; i < steps; ++i) {
            uint256 k = _rand(100);
            if (k < 14) _randomSwap();
            else if (k < 30) _randomBorrow();
            else if (k < 58) _randomBatch(i);
            else if (k < 64) _randomDoor();
            else if (k < 70) _randomSupply();
            else if (k < 76) _randomOrder();
            else if (k < 80) _exec(address(this), address(pair), abi.encodeWithSignature("liquidate()"));
            else if (k < 84) _randomAdmin();
            else _randomWarp();
            _cutDriftCheck(_label(string.concat("walk step ", vm.toString(i))));
        }
        _closeAll();
        _cutDriftCheck(_label("walk closed"));
    }

    function _holder(uint256 i) internal view returns (address who_) {
        who_ = i == 0 ? borrower : i == 1 ? borrower2 : address(this);
    }

    function _randomBorrow() internal {
        address who = _holder(_rand(3));
        bool isToken0 = _rand(2) == 0;
        uint256 n = _rand(3) == 0 ? 2 + _rand(5) : 1;
        _ladder(who, isToken0, n, int16(int256(_rand(4) == 0 ? 1 + _rand(4) : 8 + _rand(40))), 1 + _rand(2));
    }

    function _randomSwap() internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        bool isToken0Out = _rand(2) == 0;
        uint256 reserveIn = isToken0Out ? r1 : r0;
        uint256 amountIn = 1 + _rand(_rand(4) == 0 ? reserveIn / 4 : reserveIn / 40);
        _swapIn(_rand(2) == 0 ? taker : taker2, isToken0Out, uint128(amountIn));
    }

    function _randomBatch(uint256 i) internal {
        address who = _holder(_rand(3));
        LoanId[] memory live = _liveOf(who);
        if (live.length == 0) return;
        uint256 k = 1 + _rand(live.length < 9 ? live.length : 9);
        Action[] memory actions = new Action[](k);
        for (uint256 j; j < k; ++j) {
            actions[j] = _randomLoanAction(who, live, j);
        }
        if (who == address(this) && _rand(3) == 0) {
            _clearScript();
            (address[] memory targets, address[] memory callers, bytes[] memory data) = _curatedCalls();
            uint256 c = _rand(data.length);
            _schedule(1 + _rand(k), callers[c], targets[c], data[c]);
        }
        _compare(string.concat("random batch ", vm.toString(i)), who, actions);
        _clearScript();
        uint64 flags = pair.getPausedMask();
        if (flags != 0 && _rand(2) == 0) {
            _exec(address(this), address(factory), abi.encodeCall(IUniPoolFactory.unpause, (flags, _pairs())));
        }
    }

    function _randomLoanAction(address who, LoanId[] memory live, uint256 j) internal returns (Action memory action_) {
        LoanId id = live[(j + _rand(live.length)) % live.length];
        uint256 c = _rand(10);
        LoanInfo memory loan = pair.getLoan(id);
        if (c < 5) {
            action_ = _repayPart(id, uint8(_rand(3)), _rand(3) == 0);
        } else if (c < 7) {
            action_ = _toggle(id);
        } else if (c == 7) {
            action_ = _transfer(id, who == borrower ? borrower2 : _rand(2) == 0 ? borrower : address(receiver));
        } else if (c == 8) {
            int24 step = int24(int256(1 + _rand(4)));
            action_ = _move(id, _rand(2) == 0 ? loan.tick + step : loan.tick - step);
        } else {
            LoanId[] memory one = new LoanId[](1);
            one[0] = id;
            action_ = _toggles(one, loan.isLent);
        }
    }

    function _randomDoor() internal {
        address who = _holder(_rand(3));
        LoanId[] memory live = _liveOf(who);
        if (live.length == 0) return;
        _door(who, _randomLoanAction(who, live, 0));
    }

    function _randomSupply() internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        bool isToken0 = _rand(2) == 0;
        address who = _rand(2) == 0 ? lp2 : seeder;
        if (_rand(2) == 0) {
            uint128 assets = uint128(1 + _rand((isToken0 ? r0 : r1) / 60));
            _exec(who, address(pair), abi.encodeCall(IUniPoolPairCore.lendAssets, (isToken0, assets, address(0))));
            return;
        }
        uint128 shares = pair.getSupplyPositionSharesOf(who, isToken0);
        shares = shares == 0 ? 1 : uint128(1 + _rand(shares));
        _exec(who, address(pair), abi.encodeCall(IUniPoolPairCore.unlendShares, (isToken0, shares, address(0))));
    }

    function _randomOrder() internal {
        if (_rand(5) < 3) {
            bool inputIsToken0 = _rand(2) == 0;
            int24 d = int24(int256(1 + _rand(6))) * _ticksPerPercent();
            int24 tick = inputIsToken0 ? _spotTick() - d : _spotTick() + d;
            uint128 amount = _usualAmount(inputIsToken0);
            (bool placed, bytes memory ret) = _exec(
                maker,
                address(pair),
                abi.encodeCall(IUniPoolPairCore.placeOrder, (inputIsToken0, tick, amount, _rand(2) == 0, address(0)))
            );
            if (placed) {
                (,, bytes memory batch) = abi.decode(ret, (uint256, uint128, bytes));
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            }
            return;
        }
        uint256 next = pair.getNextOrderId();
        if (next <= 1) return;
        uint256 orderId = 1 + _rand(next - 1);
        if (pair.getOrder(orderId).owner != maker) return;
        bytes memory held = OrderBook.batchOf(address(pair), orderId);
        bool collect = _rand(2) == 0;
        (bool ok, bytes memory out) = _exec(
            maker,
            address(pair),
            collect
                ? abi.encodeCall(IUniPoolPairCore.collectOrder, (orderId, address(0), held))
                : abi.encodeCall(IUniPoolPairCore.cancelOrder, (orderId, 0, _rand(2) == 0, address(0), held))
        );
        if (!ok) return;
        bytes memory kept;
        if (collect) (,, kept) = abi.decode(out, (uint256, uint256, bytes));
        else (, kept) = abi.decode(out, (uint256, bytes));
        OrderBook.keep(OrderBook.BOOK, address(pair), kept);
    }

    function _randomAdmin() internal {
        if (_rand(2) == 0) {
            uint64 flag = _rand(2) == 0 ? PairConstants.PAUSE_REPAY : PairConstants.PAUSE_EXECUTE_FOR;
            _exec(
                address(this),
                address(factory),
                _rand(2) == 0
                    ? abi.encodeCall(IUniPoolFactory.pause, (flag, _pairs()))
                    : abi.encodeCall(IUniPoolFactory.unpause, (flag, _pairs()))
            );
            return;
        }
        uint32[3] memory bases = [uint32(0), 20_000, 80_000];
        _exec(
            address(this),
            address(factory),
            abi.encodeCall(IUniPoolFactory.setInterestRates, (_params(bases[_rand(3)]), _side(_rand(2) == 0)))
        );
    }

    function _randomWarp() internal {
        uint256 r = _rand(6);
        _warp(r == 0 ? 3 days + _rand(20 days) : r < 3 ? 6 hours + _rand(2 days) : 1 + _rand(2 hours));
    }

    function _closeAll() internal {
        _exec(
            address(this),
            address(factory),
            abi.encodeCall(IUniPoolFactory.unpause, (PairConstants.PAUSE_ALL, _pairs()))
        );
        for (uint256 h; h < 3; ++h) {
            address who = _holder(h);
            LoanId[] memory live = _liveOf(who);
            if (live.length == 0) continue;
            _compare(string.concat("close all ", vm.toString(h)), who, _repays(_reversed(live), 0, false));
        }
    }
}

abstract contract UniPoolPairBatchSettledPreambleScenarios is UniPoolPairBatchSettledPreambleActions {
    function test_batch_repaysAcrossNineTicksMatchTheirSplit() public {
        _scenario("nine ticks");
        LoanId[] memory ids = _ladder(borrower, true, 9, 10, 1);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        _compare("ascending full", borrower, _repays(ids, 0, false));
        vm.revertToState(root);
        _compare("descending full", borrower, _repays(_reversed(ids), 0, false));
        vm.revertToState(root);
        _compare("all half", borrower, _repays(ids, 1, false));
        vm.revertToState(root);
        _compare("all half in cash", borrower, _repays(ids, 1, true));
        vm.revertToState(root);
        Action[] memory mixed = new Action[](9);
        for (uint256 i; i < 9; ++i) {
            mixed[i] = _repayPart(ids[i], uint8(i % 3), false);
        }
        _compare("full and partial", borrower, mixed);
        vm.revertToState(root);
        _compare("lend all", borrower, _one(_toggles(ids, false)));
        _compare("lent full", borrower, _repays(_reversed(ids), 0, false));
        vm.revertToState(root);
        _compare("lend all", borrower, _one(_toggles(ids, false)));
        _compare("lent half in cash", borrower, _repays(ids, 1, true));
    }

    function test_batch_tickEmptiedMidBatchMatchesItsSplit() public {
        _scenario("tick emptied");
        LoanId[] memory ids = _ladder(borrower2, false, 9, 12, 3);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        Action[] memory actions = new Action[](7);
        actions[0] = _repayPart(ids[0], 0, false);
        actions[1] = _repayPart(ids[3], 1, false);
        actions[2] = _repayPart(ids[1], 0, false);
        actions[3] = _repayPart(ids[2], 0, false);
        actions[4] = _repayPart(ids[6], 0, false);
        actions[5] = _repayPart(ids[4], 0, false);
        actions[6] = _repay(ids[3], pair.getLoan(ids[3]).amount - pair.getLoan(ids[3]).amount / 2, false);
        _compare("empty a tick then more", borrower2, actions);
        vm.revertToState(root);
        _compare("empty every tick", borrower2, _repays(ids, 0, false));
    }

    function test_batch_multiplierResetPendingReRunsThePreamble() public {
        _scenario("reset pending");
        LoanId[] memory only0 = _ladder(borrower, true, 1, 20, 1);
        LoanId[] memory side1 = _ladder(borrower, false, 9, 20, 3);
        if (!_hosted(only0) || !_hosted(side1)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        Action[] memory actions = new Action[](3);
        actions[0] = _repayPart(only0[0], 0, false);
        actions[1] = _repayPart(side1[0], 0, false);
        actions[2] = _repayPart(side1[1], 1, false);
        _compare("last loan of a side first", borrower, actions);
        vm.revertToState(root);
        actions = new Action[](4);
        actions[0] = _repayPart(side1[0], 1, false);
        actions[1] = _repayPart(only0[0], 0, false);
        actions[2] = _repayPart(side1[1], 0, false);
        actions[3] = _toggle(side1[2]);
        _compare("last loan of a side mid batch", borrower, actions);
        vm.revertToState(root);
        Action[] memory first = new Action[](8);
        for (uint256 i; i < 8; ++i) {
            first[i] = _repayPart(side1[i], 0, false);
        }
        Action[] memory last = new Action[](4);
        last[0] = _repayPart(only0[0], 0, false);
        last[1] = _toggle(side1[8]);
        last[2] = _repayPart(side1[8], 1, false);
        last[3] = _transfer(side1[8], borrower2);
        _compare("a side emptied then a transfer", borrower, _join(first, last));
        vm.revertToState(root);
        Action[] memory end = new Action[](3);
        end[0] = _repayPart(only0[0], 0, false);
        end[1] = _toggle(side1[8]);
        end[2] = _repayPart(side1[8], 0, false);
        _compare("both sides emptied", borrower, _join(first, end));
    }

    function test_batch_sixDueTicksAtEntryMatchTheirSplit() public {
        _scenario("six due ticks");
        _dueAtEntry(6, 30 days, true);
    }

    function test_batch_parkedBacklogMatchesItsSplit() public {
        _scenario("seventy due ticks");
        _dueAtEntry(70, 60 days, false);
    }

    function _dueAtEntry(uint256 dueTicks, uint256 age, bool walkFinishes) internal {
        LoanId[] memory healthy = _ladder(borrower, false, 9, 40, 2);
        LoanId[] memory near = _ladder(borrower, true, 1, 2, 1);
        if (!_hosted(healthy) || !_hosted(near)) return;
        (uint256 r0,) = pair.getReserves();
        for (uint256 i; i < dueTicks; ++i) {
            _borrowOne(seeder, true, uint128(r0 / 1500), _liquidationTick(true, int16(int256(3 + i))));
        }
        _rates(80_000, 0);
        _warp(age);
        uint256 root = vm.snapshotState();
        _compare("due then healthy full", borrower, _repays(healthy, 0, false));
        vm.revertToState(root);
        _compare("due then healthy half in cash", borrower, _repays(healthy, 1, true));
        vm.revertToState(root);
        Action[] memory actions = new Action[](4);
        actions[0] = _repayPart(healthy[0], 0, false);
        actions[1] = _toggle(healthy[1]);
        actions[2] = _repayPart(near[0], 0, false);
        actions[3] = _repayPart(healthy[2], 0, false);
        _compare("includes a due loan", borrower, actions);
        vm.revertToState(root);
        actions = new Action[](3);
        actions[0] = _toggle(healthy[3]);
        actions[1] = _transfer(healthy[4], borrower2);
        actions[2] = _repayPart(healthy[5], 1, false);
        _compare("toggle and transfer first", borrower, actions);
        // each loan door as the batch's first action runs the preamble: the walk that liquidates the due ticks
        // (or parks past its budget, which reverts a fenced door in the batch as in its split)
        vm.revertToState(root);
        actions = new Action[](2);
        actions[0] = _transfer(healthy[6], borrower2);
        actions[1] = _repayPart(healthy[7], 0, false);
        (, BatchOutcome memory batch) = _compare("transfer first", borrower, actions);
        if (walkFinishes) assertTrue(batch.ok, _label("transfer first lands"));
        vm.revertToState(root);
        actions = new Action[](3);
        actions[0] = _move(healthy[7], pair.getLoan(healthy[7]).tick + 2);
        actions[1] = _toggle(healthy[8]);
        actions[2] = _repayPart(healthy[6], 1, false);
        (, batch) = _compare("move first", borrower, actions);
        if (walkFinishes) assertTrue(batch.ok, _label("move first lands"));
        vm.revertToState(root);
        LoanId[] memory two = new LoanId[](2);
        (two[0], two[1]) = (healthy[3], healthy[4]);
        actions = new Action[](2);
        actions[0] = _toggles(two, pair.getLoan(two[0]).isLent);
        actions[1] = _repayPart(healthy[5], 0, false);
        (, batch) = _compare("toggles first", borrower, actions);
        if (walkFinishes) assertTrue(batch.ok, _label("toggles first land"));
    }

    function test_batch_pauseBitsAndPausesFromTheCallbackMatchTheirSplit() public {
        _scenario("pause bits");
        LoanId[] memory ids = _ladder(address(this), true, 9, 15, 2);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        uint64[3] memory before = [PairConstants.PAUSE_REPAY, PairConstants.PAUSE_EXECUTE_FOR, PairConstants.PAUSE_ALL];
        for (uint256 i; i < before.length; ++i) {
            factory.pause(before[i], _pairs());
            _compare(string.concat("paused before ", vm.toString(before[i])), address(this), _repays(ids, 0, false));
            vm.revertToState(root);
        }
        uint64[6] memory inCallback = [
            PairConstants.PAUSE_REPAY,
            PairConstants.PAUSE_EXECUTE_FOR,
            PairConstants.PAUSE_TRANSFER_LOAN,
            PairConstants.PAUSE_LEND_COLLATERAL,
            PairConstants.PAUSE_MOVE_LOAN_DOWN | PairConstants.PAUSE_MOVE_LOAN_UP,
            PairConstants.PAUSE_ALL
        ];
        for (uint256 i; i < inCallback.length; ++i) {
            for (uint256 at = 1; at <= 5; at += 2) {
                _clearScript();
                _schedule(
                    at,
                    address(this),
                    address(factory),
                    abi.encodeCall(IUniPoolFactory.pause, (inCallback[i], _pairs()))
                );
                _compare(
                    string.concat("pause ", vm.toString(inCallback[i]), " at callback ", vm.toString(at)),
                    address(this),
                    _mixedOf(ids)
                );
                vm.revertToState(root);
            }
        }
        _clearScript();
    }

    function test_batch_mixedLoanDoorsMatchTheirSplit() public {
        _scenario("mixed loan doors");
        LoanId[] memory ids = _ladder(address(this), true, 9, 16, 2);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        _compare("mixed", address(this), _mixedOf(ids));
        vm.revertToState(root);
        _compare("lend all", address(this), _one(_toggles(ids, false)));
        Action[] memory lent = new Action[](5);
        lent[0] = _repayPart(ids[0], 1, true);
        lent[1] = _toggle(ids[1]);
        lent[2] = _transfer(ids[2], borrower2);
        LoanId[] memory three = new LoanId[](3);
        (three[0], three[1], three[2]) = (ids[3], ids[4], ids[5]);
        lent[3] = _toggles(three, true);
        lent[4] = _repayPart(ids[6], 0, false);
        _compare("lent then mixed", address(this), lent);
    }

    function test_batch_transferToACallbackReceiverMatchesItsSplit() public {
        _scenario("transfer callback");
        LoanId[] memory ids = _ladder(address(this), false, 6, 14, 2);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        Action[] memory actions = new Action[](6);
        actions[0] = _repayPart(ids[0], 1, false);
        actions[1] = _transfer(ids[1], address(receiver));
        actions[2] = _repayPart(ids[2], 0, false);
        actions[3] = _transfer(ids[3], address(receiver));
        actions[4] = _toggle(ids[4]);
        actions[5] = _repayPart(ids[5], 0, false);
        uint256 before = receiver.received();
        _compare("plain receiver", address(this), actions);
        assertEq(receiver.received(), before + 2, _label("the receiver took both callbacks"));
        assertEq(pair.getLoan(ids[1]).owner, address(receiver), _label("the receiver owns the loan"));
        vm.revertToState(root);
        bytes[] memory acts = _receiverActions();
        for (uint256 i; i < acts.length; ++i) {
            _clearScript();
            _schedule(2, address(this), i < 3 ? address(factory) : address(pair), acts[i]);
            _compare(string.concat("receiver acts ", vm.toString(i)), address(this), actions);
            vm.revertToState(root);
        }
        _clearScript();
    }

    function test_transferLoan_toACallbackReceiverRunsItsCallback() public {
        _scenario("direct transfer callback");
        LoanId[] memory ids = _ladder(borrower, true, 1, 14, 1);
        if (!_hosted(ids)) return;
        uint256 before = receiver.received();
        vm.prank(borrower);
        pair.transferLoan(ids[0], address(receiver));
        assertEq(receiver.received(), before + 1, _label("the receiver took the callback"));
        assertEq(callbacks, 1, _label("the callback reached the host"));
        assertEq(pair.getLoan(ids[0]).owner, address(receiver), _label("the receiver owns the loan"));
    }

    function test_batch_adminAndHostileCallbacksMatchTheirSplit() public {
        _scenario("admin callbacks");
        _age();
        LoanId[] memory ids = _ladder(address(this), true, 9, 14, 2);
        LoanId[] memory other = _ladder(address(this), false, 2, 14, 1);
        if (!_hosted(ids) || !_hosted(other)) return;
        _bothSidesToTheEdge();
        uint256 root = vm.snapshotState();
        (address[] memory targets, address[] memory callers, bytes[] memory data) = _curatedCalls();
        for (uint256 i; i < data.length; ++i) {
            for (uint256 at = 1; at <= 6; at += 5) {
                _clearScript();
                if (i == 3) _schedule(at, callers[2], targets[2], data[2]);
                _schedule(at, callers[i], targets[i], data[i]);
                _compare(
                    string.concat("curated ", vm.toString(i), " at ", vm.toString(at)), address(this), _mixedOf(ids)
                );
                vm.revertToState(root);
            }
        }
        _clearScript();
    }

    function test_batch_frontWriteOffReRunsThePreamble() public {
        _scenario("front write-off");
        uint256 root = vm.snapshotState();
        _writeOff(borrower, true, 10);
        vm.revertToState(root);
        _writeOff(borrower2, false, 5);
    }

    function _writeOff(address who, bool isToken0, uint256 divisor) internal {
        LoanId[] memory ids = _ladder(who, isToken0, 9, 30, 1);
        if (!_hosted(ids)) return;
        (uint256 r0, uint256 r1) = pair.getReserves();
        for (uint256 i; i < 6; ++i) {
            (int16 offset,) = _roomyOffset(isToken0, int16(int256(1 + i % 3)), 2);
            _borrowOne(seeder, isToken0, uint128((isToken0 ? r0 : r1) / 1500), _liquidationTick(isToken0, offset));
        }
        _warp(1 hours);
        pair.updateState();
        _storeFront(isToken0, divisor);
        uint256 root = vm.snapshotState();
        _compare(string.concat("write-off then repays ", vm.toString(divisor)), who, _repays(ids, 0, false));
        vm.revertToState(root);
        _compare(string.concat("write-off then halves ", vm.toString(divisor)), who, _repays(ids, 1, false));
    }

    function test_batch_writeOffThatArmsTicksReRunsThePreamble() public {
        _scenario("write-off arms ticks");
        uint256 clean = vm.snapshotState();
        uint256[5] memory divisors = [uint256(2), 3, 5, 10, 20];
        for (uint256 i; i < divisors.length; ++i) {
            _writeOffArms(borrower, true, divisors[i]);
            vm.revertToState(clean);
            _writeOffArms(borrower2, false, divisors[i]);
            vm.revertToState(clean);
        }
    }

    function _writeOffArms(address who, bool isToken0, uint256 divisor) internal {
        LoanId[] memory ids = _ladder(who, isToken0, 9, 30, 1);
        if (!_hosted(ids)) return;
        (uint256 r0, uint256 r1) = pair.getReserves();
        for (uint256 i; i < 6; ++i) {
            uint128 amount = uint128((isToken0 ? r0 : r1) / 1500);
            _borrowOne(seeder, isToken0, amount, _liquidationTick(isToken0, int16(int256(i % 3))));
        }
        _warp(1 hours);
        pair.updateState();
        uint256 spot = _spotWad();
        uint256 edge = isToken0 ? spot / 10 : spot * 10;
        _storeBand(edge, edge);
        _storeFront(isToken0, divisor);
        uint256 root = vm.snapshotState();
        _compare(string.concat("arms then repays ", vm.toString(divisor)), who, _repays(ids, 0, false));
        vm.revertToState(root);
        _compare(string.concat("arms then halves ", vm.toString(divisor)), who, _repays(ids, 1, true));
        vm.revertToState(root);
        LoanId[] memory two = new LoanId[](2);
        (two[0], two[1]) = (ids[0], ids[1]);
        _compare(string.concat("arms then two ", vm.toString(divisor)), who, _repays(two, 0, false));
    }

    function test_batch_movesBetweenLoanDoorsMatchTheirSplit() public {
        _scenario("moves");
        LoanId[] memory ids = _ladder(address(this), true, 6, 20, 1);
        LoanId[] memory other = _ladder(address(this), false, 3, 20, 1);
        if (!_hosted(ids) || !_hosted(other)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        int24 lowest = _lowestAdmittedTick(ids[1]);
        Action[] memory actions = new Action[](6);
        actions[0] = _repayPart(ids[0], 0, false);
        actions[1] = _move(ids[1], lowest == type(int24).min ? pair.getLoan(ids[1]).tick - 1 : lowest);
        actions[2] = _repayPart(ids[2], 1, false);
        actions[3] = _move(ids[3], pair.getLoan(ids[3]).tick + 3);
        actions[4] = _repayPart(other[0], 0, false);
        actions[5] = _move(other[1], pair.getLoan(other[1]).tick - 1);
        _compare("moves between repays", address(this), actions);
        vm.revertToState(root);
        Action[] memory moves = new Action[](4);
        moves[0] = _move(ids[4], pair.getLoan(ids[4]).tick + 1);
        moves[1] = _move(ids[5], pair.getLoan(ids[5]).tick - 1);
        moves[2] = _move(ids[4], pair.getLoan(ids[4]).tick);
        moves[3] = _repayPart(ids[5], 0, false);
        _compare("move there and back", address(this), moves);
    }

    function test_moveLoanTick_toTheLowestAdmittedTickLeavesNoTickDue() public {
        _scenario("lowest admitted tick");
        LoanId[] memory ids = _ladder(address(this), true, 3, 20, 1);
        LoanId[] memory other = _ladder(address(this), false, 3, 20, 1);
        if (!_hosted(ids) || !_hosted(other)) return;
        _warp(10 minutes);
        pair.stabilize();
        _assertNothingDue("before the moves");
        for (uint256 i; i < 3; ++i) {
            _moveToLowestAndCheck(ids[i]);
            _moveToLowestAndCheck(other[i]);
        }
    }

    function _moveToLowestAndCheck(LoanId loanId) internal {
        LoanInfo memory loan = pair.getLoan(loanId);
        int24 strict = _liquidationTick(loan.isToken0, -pair.getTickBuffer());
        int24[3] memory below = [strict - 3, strict - 2, strict + pair.getTickBuffer() - 2];
        for (uint256 i; i < below.length; ++i) {
            if (below[i] >= loan.tick) continue;
            uint256 snap = vm.snapshotState();
            (, BatchOutcome memory refused) = _compare(
                string.concat("to the gate's edge ", vm.toString(int256(below[i]))),
                address(this),
                _one(_move(loanId, below[i]))
            );
            assertFalse(refused.ok, _label("a tick at or below the strict tick plus the buffer is refused"));
            vm.revertToState(snap);
        }
        int24 lowest = _lowestAdmittedTick(loanId);
        if (lowest == type(int24).min) return;
        Action[] memory actions = new Action[](2);
        actions[0] = _move(loanId, lowest);
        actions[1] = _toggle(loanId);
        _compare(string.concat("to the lowest admitted tick ", vm.toString(int256(lowest))), address(this), actions);
        assertEq(pair.getLoan(loanId).tick, lowest, _label("the loan moved"));
        _assertNothingDue("after the move");
    }

    function test_batch_randomWalkMatchesItsSplit() public {
        _walk(1, 90);
    }

    function test_batch_otherDoorsBetweenLoanDoorsReRunThePreamble() public {
        _scenario("other doors between loan doors");
        LoanId[] memory ids = _ladder(address(this), true, 6, 16, 2);
        if (!_hosted(ids)) return;
        (uint256 r0, uint256 r1) = pair.getReserves();
        pair.mint(uint128(r0 / 100), uint128(r1 / 100), address(this), "");
        pair.lendAssets(false, uint128(r1 / 100), address(0));
        (uint256 orderId,) =
            pair.placeOrderTracked(true, _spotTick() - 3 * _ticksPerPercent(), _usualAmount(true), false, address(0));
        _warp(1 hours);
        Action[] memory actions = new Action[](9);
        actions[0] = _repayPart(ids[0], 0, false);
        actions[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.BURN),
            data: abi.encode(lpOf(address(pair)).balanceOf(address(this)) / 2, address(0))
        });
        actions[2] = _repayPart(ids[1], 1, false);
        actions[3] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_SHARES),
            data: abi.encode(false, pair.getSupplyPositionSharesOf(address(this), false) / 2, address(0))
        });
        actions[4] = _toggle(ids[2]);
        actions[5] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), data: abi.encode(orderId, 0, false, address(0))
        });
        actions[6] = _transfer(ids[3], borrower2);
        actions[7] = _repayPart(ids[4], 0, false);
        actions[8] = _move(ids[5], pair.getLoan(ids[5]).tick + 1);
        (BatchOutcome memory split, BatchOutcome memory batch) =
            _compare("other doors between loan doors", address(this), actions);
        assertTrue(batch.ok, _label("the batch goes through"));
        assertEq(batch.preambles + 2, split.preambles, _label("only a loan door behind a loan door skips"));
    }

    function test_batch_standingDelegationRunByAnExecutorMatchesItsSplit() public {
        _scenario("standing delegation");
        address signer = vm.addr(SIGNER_KEY);
        token0.mint(signer, ACTOR_BALANCE);
        token1.mint(signer, ACTOR_BALANCE);
        vm.startPrank(signer);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        LoanId[] memory ids = _ladder(signer, true, 9, 16, 2);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        _compare("signed repays", signer, _repays(ids, 0, false));
        vm.revertToState(root);
        Action[] memory actions = _mixedOf(ids);
        actions[3] = _transfer(ids[3], borrower2);
        _compare("signed loan doors", signer, actions);
        vm.revertToState(root);
        _clearScript();
        _schedule(
            2,
            address(this),
            address(factory),
            abi.encodeCall(IUniPoolFactory.setTickBuffer, (pair.getTickBuffer() + 5, _pairs()))
        );
        _compare("signed loan doors with an admin callback", signer, actions);
        _clearScript();
    }

    function test_batch_skipsThePreambleOnlyBehindASettledLoanDoor() public {
        _scenario("preamble count");
        LoanId[] memory ids = _ladder(address(this), true, 9, 16, 2);
        LoanId[] memory only1 = _ladder(address(this), false, 1, 16, 1);
        if (!_hosted(ids) || !_hosted(only1)) return;
        _warp(1 hours);
        uint256 root = vm.snapshotState();
        Action[] memory actions = _mixedOf(ids);
        (BatchOutcome memory split, BatchOutcome memory batch) = _compare("settled loan doors", address(this), actions);
        assertTrue(batch.ok, _label("the mixed batch goes through"));
        assertEq(split.preambles, actions.length, _label("each split action runs its preamble"));
        assertEq(batch.preambles, 1, _label("a settled batch runs one preamble"));
        vm.revertToState(root);
        Action[] memory reset = new Action[](3);
        reset[0] = _repayPart(only1[0], 0, false);
        reset[1] = _repayPart(ids[0], 0, false);
        reset[2] = _repayPart(ids[1], 0, false);
        (, batch) = _compare("a side emptied", address(this), reset);
        assertTrue(batch.ok, _label("the emptying batch goes through"));
        assertEq(batch.preambles, 2, _label("a pending multiplier reset re-runs the next preamble"));
        vm.revertToState(root);
        _storeFront(true, 10);
        (, batch) = _compare("a write-off", address(this), _repays(ids, 0, false));
        assertTrue(batch.ok, _label("the write-off batch goes through"));
        assertGt(batch.preambles, 1, _label("a front write-off re-runs the next preamble"));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleDefaultCurveTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: OnePercentGrid.TIER, curve: 4, decimals: 0, fees: 0 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleFinestGridTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 17, curve: 1, decimals: 1, fees: 2 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleBasisPointGridTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 100, curve: 2, decimals: 2, fees: 3 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleFiveBasisPointsGridTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 500, curve: 0, decimals: 3, fees: 4 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleTenBasisPointsGridTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 1000, curve: 5, decimals: 4, fees: 1 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleThirtyBasisPointsGridTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 3000, curve: 3, decimals: 0, fees: 5 });
    }
}

contract UniPoolPairBatchSettledPreambleCeilingCurveTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 500, curve: 9, decimals: 3, fees: 2 });
    }

    function _hosted(LoanId[] memory ids) internal view override returns (bool hosted_) {
        assertEq(ids.length, 0, _label("the ceiling curve lends at no tick past its tick buffer"));
        hosted_ = false;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleSteepCurveTest is UniPoolPairBatchSettledPreambleScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: OnePercentGrid.TIER, curve: 8, decimals: 1, fees: 4 });
    }
}
