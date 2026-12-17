// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";

import { Action, InterestParams, LoanId, MoveLoanTickParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_A, MAX_GAMMA, MAX_RAMP_TIME, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairIntents } from "../../src/libraries/UniPoolPairIntents.sol";
import { UniPoolPairLend } from "../../src/libraries/UniPoolPairLend.sol";
import { UniPoolPairMoveLoan } from "../../src/libraries/UniPoolPairMoveLoan.sol";
import { UniPoolPairRepay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairTransferLoan } from "../../src/libraries/UniPoolPairTransferLoan.sol";
import {
    deployUniPoolCapacityModelCurve,
    deployUniPoolPair,
    deployUniPoolPairViews
} from "../utils/DeployArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { netStorageWrites } from "../utils/StateDiff.sol";
import { UniPoolPairBatchSettledPreambleActions } from "./UniPoolPairBatchSettledPreamble.t.sol";
import { BatchCell, BatchOutcome } from "./UniPoolPairBatchSettledPreambleFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

/// @dev An admin call at an extreme its setter accepts, and whether the pair refuses it under its lock.
struct AdminCall {
    string name;
    bytes data;
    bool accepted;
    bool lockRefuses;
}

abstract contract UniPoolPairBatchSettledPreambleGuards is UniPoolPairBatchSettledPreambleActions {
    uint256 internal constant WALK_INPUTS = 19;

    bytes32[] internal walkBefore;
    bytes32[] internal walkAfter;
    bool internal setterOk;

    // ------------------------------------------------------------------------------------------------------------
    // Nobody passes the settled flag
    // ------------------------------------------------------------------------------------------------------------

    function test_settledFlag_noCallerRunsALibraryEntryDirectly() public {
        _scenario("library entries called directly");
        LoanId[] memory ids = _ladder(address(this), true, 6, 20, 1);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        (string[4] memory names, address[4] memory libs, bytes[4] memory data) = _settledEntries(ids);
        address[4] memory callers = [address(this), borrower, address(factory), address(pair)];
        address implementation = UpgradeableBeacon(factory.getPairBeacon()).implementation();
        for (uint256 i; i < 4; ++i) {
            // the very library the pair runs: its address is linked into the delegated batch's code
            assertTrue(_holds(address(UniPoolPairIntents).code, libs[i]), _label(string.concat(names[i], ": linked")));
            if (i >= 2) assertTrue(_holds(implementation.code, libs[i]), _label(string.concat(names[i], ": pair")));
            for (uint256 c; c < callers.length; ++c) {
                _assertLibraryRefuses(
                    string.concat(names[i], " called by ", vm.toString(callers[c])), libs[i], data[i], callers[c]
                );
            }
        }
    }

    function _assertLibraryRefuses(string memory what, address lib, bytes memory data, address caller) internal {
        (bytes32[] memory before,) = _ledger();
        bytes32 views = _viewsHash();
        vm.startStateDiffRecording();
        vm.prank(caller);
        (bool refused, bytes memory ret) = _refusedCall(lib, data);
        (, uint256 slots) = netStorageWrites(vm.stopAndReturnStateDiff());
        assertTrue(refused, _label(string.concat(what, ": refused")));
        // Solidity's call guard on a library's state-changing entry: outside a DELEGATECALL it reverts bare
        assertEq(ret.length, 0, _label(string.concat(what, ": the library call guard")));
        assertEq(slots, 0, _label(string.concat(what, ": no storage written on any account")));
        (bytes32[] memory after_,) = _ledger();
        assertEq(keccak256(abi.encode(after_)), keccak256(abi.encode(before)), _label(what));
        assertEq(_viewsHash(), views, _label(string.concat(what, ": the pair's views")));
    }

    function _refusedCall(address target, bytes memory data) internal returns (bool refused_, bytes memory ret_) {
        bool landed;
        (landed, ret_) = target.call(data);
        refused_ = !landed;
    }

    function test_settledFlag_thePairRoutesNoLibraryEntry() public {
        _scenario("library selectors sent to the pair");
        LoanId[] memory ids = _ladder(address(this), true, 6, 20, 1);
        if (!_hosted(ids)) return;
        _warp(1 hours);
        (string[4] memory names,, bytes[4] memory data) = _settledEntries(ids);
        // the production implementation, not the fixture's harness: its fallback serves the views satellite
        UpgradeableBeacon(factory.getPairBeacon())
            .upgradeTo(address(deployUniPoolPair(address(deployUniPoolPairViews()))));
        bytes4[] memory pairSelectors = _selectorsOf("UniPoolPair");
        bytes4[] memory viewSelectors = _selectorsOf("UniPoolPairViews");
        address[4] memory callers = [address(this), borrower, address(factory), stranger];
        for (uint256 i; i < 4; ++i) {
            _assertNoSelector(names[i], bytes4(data[i]), pairSelectors, ": no pair function");
            _assertNoSelector(names[i], bytes4(data[i]), viewSelectors, ": no view");
            for (uint256 c; c < callers.length; ++c) {
                _assertPairRefuses(
                    string.concat(names[i], " sent to the pair by ", vm.toString(callers[c])), data[i], callers[c]
                );
            }
        }
    }

    function _assertNoSelector(string memory name, bytes4 selector, bytes4[] memory known, string memory what)
        internal
        view
    {
        for (uint256 k; k < known.length; ++k) {
            assertTrue(known[k] != selector, _label(string.concat(name, what)));
        }
    }

    function _assertPairRefuses(string memory what, bytes memory data, address caller) internal {
        bytes32 views = _viewsHash();
        vm.startStateDiffRecording();
        vm.prank(caller);
        (bool refused,) = _refusedCall(address(pair), data);
        (, uint256 slots) = netStorageWrites(vm.stopAndReturnStateDiff());
        assertTrue(refused, _label(string.concat(what, ": refused")));
        assertEq(slots, 0, _label(string.concat(what, ": no storage written on any account")));
        assertEq(_viewsHash(), views, _label(string.concat(what, ": the pair's views")));
    }

    function test_preamble_everyDirectLoanDoorRunsIt() public {
        _scenario("direct loan doors");
        (LoanId[] memory ids, bool hosted) = _doorLoans();
        if (!hosted) return;
        (string[5] memory names, bytes[5] memory doors) = _directDoors(ids);
        for (uint256 state; state < 2; ++state) {
            uint256 root = vm.snapshotState();
            _doorState(state);
            for (uint256 d; d < doors.length; ++d) {
                uint256 snap = vm.snapshotState();
                (bool ok, uint256 preambles) = _preamblesOf(address(this), doors[d]);
                string memory what = string.concat(names[d], state == 0 ? ", a block later" : ", the same block");
                assertTrue(ok, _label(string.concat(what, ": lands")));
                assertEq(preambles, 1, _label(string.concat(what, ": runs its preamble")));
                vm.revertToState(snap);
            }
            vm.revertToState(root);
        }
    }

    function test_preamble_theFirstLoanDoorOfEveryBatchRunsIt() public {
        _scenario("the first loan door of a batch");
        (LoanId[] memory ids, bool hosted) = _doorLoans();
        if (!hosted) return;
        Action[7] memory first = _firstDoors(ids);
        for (uint256 state; state < 2; ++state) {
            uint256 root = vm.snapshotState();
            _doorState(state);
            for (uint256 a; a < first.length; ++a) {
                string memory what = string.concat("kind ", vm.toString(first[a].kind), state == 0 ? " later" : " same");
                uint256 snap = vm.snapshotState();
                BatchOutcome memory alone = _runBatch(address(this), _one(first[a]));
                assertTrue(alone.ok, _label(string.concat(what, " alone: lands")));
                assertEq(alone.preambles, 1, _label(string.concat(what, " alone: runs its preamble")));
                vm.revertToState(snap);
                Action[] memory two = new Action[](2);
                (two[0], two[1]) = (first[a], _repayPart(ids[6], 1, false));
                BatchOutcome memory pair_ = _runBatch(address(this), two);
                assertTrue(pair_.ok, _label(string.concat(what, " then a repay: lands")));
                assertEq(pair_.preambles, 1, _label(string.concat(what, " then a repay: one preamble")));
                vm.revertToState(snap);
            }
            vm.revertToState(root);
        }
    }

    // ------------------------------------------------------------------------------------------------------------
    // No admin call reachable from a callback moves a walk input inside the block
    // ------------------------------------------------------------------------------------------------------------

    function test_setters_atTheirExtremesFromACallbackMoveNoWalkInput() public {
        _scenario("admin calls move no walk input");
        (LoanId[] memory ids, LoanId[] memory other) = _twoSidedLoans();
        if (ids.length == 0) return;
        _age();
        for (uint256 ramp; ramp < 2; ++ramp) {
            uint256 root = vm.snapshotState();
            // a ramp in progress: its stop is reachable, a new ramp is not
            if (ramp == 1) _rampInProgress();
            AdminCall[] memory calls = _extremeAdminCalls();
            Action memory repay = _repayPart(other[0], 0, false);
            Action memory transfer = _transfer(ids[1], address(receiver));
            for (uint256 i; i < calls.length; ++i) {
                _setterFromACallback(calls[i], repay, " from the repay callback");
                _setterFromACallback(calls[i], transfer, " from the transfer callback");
            }
            vm.revertToState(root);
        }
        _clearScript();
    }

    function test_setters_aRampFromACallbackStartsWhereTheCurveStands() public {
        _scenario("a ramp from a callback");
        (, LoanId[] memory other) = _twoSidedLoans();
        if (other.length == 0) return;
        _age();
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        // up unless A already stands at its ceiling, so the ramp has somewhere to go
        (uint64 futureAnn, uint64 futureGamma) = _rampTarget(uint256(ann) * 2 <= MAX_A, 2);
        uint64 futureTime = uint64(vm.getBlockTimestamp() + 2 days);
        AdminCall memory ramp = AdminCall({
            name: "rampAGamma",
            data: abi.encodeCall(IUniPoolFactory.rampAGamma, (futureAnn, futureGamma, futureTime, _pairs())),
            accepted: true,
            lockRefuses: false
        });
        _setterFromACallback(ramp, _repayPart(other[0], 0, false), " from the repay callback");
        _scheduleSetter(ramp.data);
        _batchCall(address(this), _one(_repayPart(other[0], 0, false)));
        assertTrue(lastScriptedOk, _label("the ramp ran inside the callback"));
        _clearScript();
        _assertRampState(ann, gamma, futureAnn, futureGamma, futureTime);
        _warp(1 days);
        (uint64 midAnn,,,,,) = pair.getCurveParams();
        assertTrue(midAnn != ann, _label("halfway the ramp has moved A"));
        assertTrue(futureAnn > ann ? midAnn < futureAnn : midAnn > futureAnn, _label("and not yet to its target"));
    }

    function _assertRampState(uint64 ann, uint64 gamma, uint64 futureAnn, uint64 futureGamma, uint64 futureTime)
        internal
        view
    {
        (uint64 initialAnn, uint64 initialGamma, uint64 targetAnn, uint64 targetGamma,, uint64 targetTime) =
            pair.getAGammaRampState();
        // the ramp starts where the curve stands and reaches its target only later
        assertEq(initialAnn, ann, _label("the ramp starts at the current A"));
        assertEq(initialGamma, gamma, _label("the ramp starts at the current gamma"));
        assertEq(targetAnn, futureAnn, _label("the ramp's target A"));
        assertEq(targetGamma, futureGamma, _label("the ramp's target gamma"));
        assertEq(targetTime, futureTime, _label("the ramp's end"));
    }

    function test_setters_theRepegParamsFromACallbackLeaveThePriceScale() public {
        _scenario("repeg params from a callback");
        (, LoanId[] memory other) = _twoSidedLoans();
        if (other.length == 0) return;
        _age();
        (uint64 extra, uint64 step, uint64 maTime) = (2e15, 3e15, 1800);
        AdminCall memory repeg = AdminCall({
            name: "setRepegParams",
            data: abi.encodeCall(IUniPoolFactory.setRepegParams, (extra, step, maTime, _pairs())),
            accepted: true,
            lockRefuses: false
        });
        _setterFromACallback(repeg, _repayPart(other[0], 0, false), " from the repay callback");
        _scheduleSetter(repeg.data);
        _batchCall(address(this), _one(_repayPart(other[0], 0, false)));
        assertTrue(lastScriptedOk, _label("the repeg params ran inside the callback"));
        _clearScript();
        (uint64 gotExtra, uint64 gotStep, uint64 gotMaTime) = pair.getRepegParams();
        assertEq(gotExtra, extra, _label("the repeg's allowed extra profit"));
        assertEq(gotStep, step, _label("the repeg's adjustment step"));
        assertEq(gotMaTime, maTime, _label("the oracle's window"));
    }

    /// @dev Every admin call at its extremes, from inside the repay and the transfer callbacks, on a pair whose
    /// multipliers stand at the edge of making a tick due, with the spot inside the band and pushed out of it on
    /// either side (where the threshold follows the spot, so a spot move would arm a tick): the batch lands as its
    /// split, with nobody's money moved by a wei, and leaves no tick due the split would have liquidated.
    function test_batch_adminCallsAtTheirExtremesMidBatchMatchTheirSplit() public {
        _scenario("admin extremes mid-batch");
        (LoanId[] memory ids, LoanId[] memory other) = _twoSidedLoans();
        if (ids.length == 0) return;
        _age();
        AdminCall[] memory calls = _extremeAdminCalls();
        uint256 base = vm.snapshotState();
        for (uint256 spot; spot < 3; ++spot) {
            vm.revertToState(base);
            if (spot != 0) assertTrue(_spotOutOfTheBand(spot == 1), _label("the spot leaves the band"));
            _toTheEdge(true);
            _toTheEdge(false);
            assertTrue(_nothingDueNow(), _label("nothing is due at the edge"));
            Action[] memory actions = _adminBatch(ids, other);
            uint256 root = vm.snapshotState();
            for (uint256 i; i < calls.length; ++i) {
                for (uint256 at = 1; at <= 2; ++at) {
                    _clearScript();
                    _schedule(at, address(this), address(factory), calls[i].data);
                    _compare(
                        string.concat(
                            calls[i].name,
                            at == 1 ? " in the repay callback" : " in the transfer callback",
                            spot == 0 ? ", spot in the band" : spot == 1 ? ", spot above the band" : ", spot below it"
                        ),
                        address(this),
                        actions
                    );
                    vm.revertToState(root);
                }
            }
        }
        _clearScript();
    }

    // ------------------------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------------------------

    function _settledEntries(LoanId[] memory ids)
        internal
        view
        returns (string[4] memory names_, address[4] memory libs_, bytes[4] memory data_)
    {
        names_[0] = "UniPoolPairRepay.repayInBatch";
        names_[1] = "UniPoolPairLend.togglesInBatch";
        names_[2] = "UniPoolPairMoveLoan.moveLoanTick";
        names_[3] = "UniPoolPairTransferLoan.transferLoan";
        libs_ = [
            address(UniPoolPairRepay),
            address(UniPoolPairLend),
            address(UniPoolPairMoveLoan),
            address(UniPoolPairTransferLoan)
        ];
        LoanId[] memory two = new LoanId[](2);
        (two[0], two[1]) = (ids[1], ids[2]);
        bytes[] memory twoBatches = new bytes[](2);
        (twoBatches[0], twoBatches[1]) = (_batchOf(ids[1]), _batchOf(ids[2]));
        RepayParams memory repay = RepayParams({
            loanId: ids[0],
            amount: pair.getLoan(ids[0]).amount,
            to: address(0),
            deadline: _deadline(),
            requireCash: false,
            callbackData: ""
        });
        MoveLoanTickParams memory move = MoveLoanTickParams({
            loanId: ids[3],
            tick: pair.getLoan(ids[3]).tick + 1,
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: ""
        });
        data_[0] = abi.encodeWithSelector(
            UniPoolPairRepay.repayInBatch.selector, repay, true, address(this), _batchOf(ids[0])
        );
        data_[1] = abi.encodeWithSelector(UniPoolPairLend.togglesInBatch.selector, two, false, true, twoBatches);
        data_[2] = abi.encodeWithSelector(UniPoolPairMoveLoan.moveLoanTick.selector, move, _batchOf(ids[3]), true);
        data_[3] = abi.encodeWithSelector(
            UniPoolPairTransferLoan.transferLoan.selector, ids[4], stranger, _batchOf(ids[4]), true
        );
    }

    function _holds(bytes memory code, address target) internal pure returns (bool found_) {
        bytes20 needle = bytes20(target);
        for (uint256 i; i + 20 <= code.length; ++i) {
            bytes20 window;
            assembly ("memory-safe") {
                window := mload(add(add(code, 32), i))
            }
            if (window == needle) return true;
        }
    }

    function _selectorsOf(string memory artifact) internal returns (bytes4[] memory selectors_) {
        string[] memory signatures = _abiOf(artifact);
        selectors_ = new bytes4[](signatures.length);
        for (uint256 i; i < signatures.length; ++i) {
            selectors_[i] = bytes4(keccak256(bytes(signatures[i])));
        }
    }

    /// @dev Nine token0 loans, two of them lent (for the unlend doors), and a token1 ladder so neither side owes a
    /// multiplier reset.
    function _doorLoans() internal returns (LoanId[] memory ids_, bool hosted_) {
        ids_ = _ladder(address(this), true, 9, 16, 1);
        LoanId[] memory other = _ladder(address(this), false, 3, 16, 1);
        hosted_ = _hosted(ids_) && _hosted(other);
        if (!hosted_) return (ids_, hosted_);
        pair.lendCollateral(ids_[7]);
        pair.lendCollateral(ids_[8]);
    }

    /// @dev State 0: a block later, accrual owed. State 1: the same block as a full preamble that settled, so the
    /// stored flags say settled and only the door's own preamble keeps it honest.
    function _doorState(uint256 state) internal {
        _warp(1 hours);
        if (state == 1) pair.stabilize();
    }

    function _directDoors(LoanId[] memory ids) internal view returns (string[5] memory names_, bytes[5] memory doors_) {
        (names_[0], names_[1], names_[2]) = ("repay", "lendCollateral", "unlendCollateral");
        (names_[3], names_[4]) = ("transferLoan", "moveLoanTick");
        RepayParams memory repay = abi.decode(_repayPart(ids[0], 1, false).data, (RepayParams));
        doors_[0] = abi.encodeCall(IUniPoolPairCore.repay, (repay, _batchOf(ids[0])));
        doors_[1] = abi.encodeCall(IUniPoolPairCore.lendCollateral, (ids[1], _batchOf(ids[1])));
        doors_[2] = abi.encodeCall(IUniPoolPairCore.unlendCollateral, (ids[7], _batchOf(ids[7])));
        doors_[3] = abi.encodeCall(IUniPoolPairCore.transferLoan, (ids[4], borrower2, _batchOf(ids[4])));
        MoveLoanTickParams memory move = MoveLoanTickParams({
            loanId: ids[5],
            tick: pair.getLoan(ids[5]).tick + 1,
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: ""
        });
        doors_[4] = abi.encodeCall(IUniPoolPairCore.moveLoanTick, (move, _batchOf(ids[5])));
    }

    function _firstDoors(LoanId[] memory ids) internal view returns (Action[7] memory first_) {
        LoanId[] memory lend = new LoanId[](2);
        (lend[0], lend[1]) = (ids[2], ids[3]);
        LoanId[] memory unlend = new LoanId[](2);
        (unlend[0], unlend[1]) = (ids[7], ids[8]);
        first_[0] = _repayPart(ids[0], 1, false);
        first_[1] = _toggle(ids[1]);
        first_[2] = _toggle(ids[7]);
        first_[3] = _toggles(lend, false);
        first_[4] = _toggles(unlend, true);
        first_[5] = _transfer(ids[4], borrower2);
        first_[6] = _move(ids[5], pair.getLoan(ids[5]).tick + 1);
    }

    function _preamblesOf(address who, bytes memory data) internal returns (bool ok_, uint256 preambles_) {
        vm.startStateDiffRecording();
        (ok_,) = _asSigner(who, data);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].kind != VmSafe.AccountAccessKind.DelegateCall || accesses[i].data.length < 4) continue;
            if (bytes4(accesses[i].data) == UPDATE_STATE) ++preambles_;
        }
    }

    function _twoSidedLoans() internal returns (LoanId[] memory ids_, LoanId[] memory other_) {
        ids_ = _ladder(address(this), true, 5, 3, 1);
        other_ = _ladder(address(this), false, 4, 3, 1);
        if (!_hosted(ids_) || !_hosted(other_)) return (new LoanId[](0), new LoanId[](0));
    }

    function _adminBatch(LoanId[] memory ids, LoanId[] memory other) internal view returns (Action[] memory actions_) {
        actions_ = new Action[](6);
        actions_[0] = _repayPart(ids[0], 0, false);
        actions_[1] = _transfer(ids[1], address(receiver));
        actions_[2] = _repayPart(other[0], 1, false);
        actions_[3] = _move(ids[2], pair.getLoan(ids[2]).tick + 1);
        actions_[4] = _toggle(other[1]);
        actions_[5] = _repayPart(ids[3], 1, false);
    }

    function _rampInProgress() internal {
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        uint64 futureAnn = ann * 2 <= MAX_A ? ann * 2 : ann / 2;
        factory.rampAGamma(futureAnn, gamma, uint64(vm.getBlockTimestamp() + 3 days), _pairs());
        _warp(6 hours);
        pair.updateState();
    }

    /// @dev Swaps in the same block until the spot leaves the band on the asked side: a push away from the band at
    /// rest prices raw and moves no anchor, and outside the band the liquidation threshold follows the spot.
    function _spotOutOfTheBand(bool above) internal returns (bool out_) {
        bool isToken0Out = !above;
        uint256 last = UniPoolPairFillHarness(address(pair)).spotWadUp();
        for (uint256 i; i < 40; ++i) {
            (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
            uint256 spot = UniPoolPairFillHarness(address(pair)).spotWadUp();
            if (above ? spot > priceBuy : spot < priceSell) return true;
            if (i == 1 && (above ? spot < last : spot > last)) isToken0Out = !isToken0Out;
            last = spot;
            (uint256 r0, uint256 r1) = pair.getReserves();
            if (!_swapIn(taker, isToken0Out, uint128((isToken0Out ? r1 : r0) / 25))) return false;
        }
    }

    function _scheduleSetter(bytes memory data) internal {
        _clearScript();
        _schedule(1, address(this), address(factory), data);
        (callbacks, lastScriptedOk) = (0, false);
    }

    function _setterFromACallback(AdminCall memory call, Action memory door, string memory where) internal {
        uint256 root = vm.snapshotState();
        _clearScript();
        _schedule(1, address(this), address(this), abi.encodeCall(this.snapWalkInputs, (false)));
        _schedule(1, address(this), address(factory), call.data);
        _schedule(1, address(this), address(this), abi.encodeCall(this.snapWalkInputs, (true)));
        callbacks = 0;
        (bool landed,) = _batchCall(address(this), _one(door));
        string memory what = string.concat(call.name, where);
        assertTrue(landed, _label(string.concat(what, ": the door lands")));
        _assertWalkInputsUnmoved(call, what);
        vm.revertToState(root);
        _clearScript();
    }

    function _assertWalkInputsUnmoved(AdminCall memory call, string memory what) internal view {
        assertEq(walkAfter.length, WALK_INPUTS, _label(string.concat(what, ": the callback ran")));
        if (call.accepted) {
            assertEq(setterOk, !call.lockRefuses, _label(string.concat(what, ": ran under the lock or was refused")));
        }
        for (uint256 i; i < WALK_INPUTS; ++i) {
            if (walkAfter[i] == walkBefore[i]) continue;
            string memory input = _pick(
                "reserve0|reserve1|A|gamma|price scale|D|curve status|spot|price buy|price sell|multiplier0|"
                "multiplier1|lowest tick0|lowest tick1|total borrowed0|total borrowed1|grid's price per tick|"
                "supply index0|supply index1",
                i
            );
            assertEq(walkAfter[i], walkBefore[i], _label(string.concat(what, ": moved the ", input)));
        }
    }

    /// @dev The scripted snapshot of the walk's inputs, taken inside the callback around the admin call.
    function snapWalkInputs(bool afterCall) external {
        require(msg.sender == address(this), "the scripted snapshot");
        bytes32[] memory inputs = _walkInputs();
        if (afterCall) {
            setterOk = lastScriptedOk;
            walkAfter = inputs;
        } else {
            walkBefore = inputs;
        }
    }

    /// @dev Every input of the liquidation walk's due check, through production views (the spot through the fill
    /// harness): the reserves, the curve (A and gamma at this timestamp, the price scale, `D`, its status, the spot),
    /// the band, the multipliers, the loan floors, the debt, the grid's price per tick and the supply indices.
    function _walkInputs() internal view returns (bytes32[] memory inputs_) {
        inputs_ = new bytes32[](WALK_INPUTS);
        (uint256 r0, uint256 r1) = pair.getReserves();
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 invariantD,,) = pair.getCurveParams();
        (inputs_[0], inputs_[1], inputs_[2], inputs_[3]) =
        (bytes32(r0), bytes32(r1), bytes32(uint256(ann)), bytes32(uint256(gamma)));
        (inputs_[4], inputs_[5], inputs_[6]) =
        (bytes32(priceScale), bytes32(invariantD), bytes32(uint256(pair.getCurveStatus())));
        try UniPoolPairFillHarness(address(pair)).spotWadUp() returns (uint256 spot) {
            inputs_[7] = bytes32(spot);
        } catch {
            inputs_[7] = bytes32(type(uint256).max);
        }
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        (inputs_[8], inputs_[9]) = (bytes32(priceBuy), bytes32(priceSell));
        (inputs_[10], inputs_[11]) = (bytes32(pair.getInterestMultiplier0()), bytes32(pair.getInterestMultiplier1()));
        (inputs_[12], inputs_[13]) =
        (bytes32(uint256(int256(pair.getLowestTick0()))), bytes32(uint256(int256(pair.getLowestTick1()))));
        (inputs_[14], inputs_[15]) = (bytes32(pair.getTotalBorrowed0()), bytes32(pair.getTotalBorrowed1()));
        (uint64 lnBase,,,) = pair.getTickGrid();
        inputs_[16] = bytes32(uint256(lnBase));
        (uint256 yield0, uint256 yield1) = pair.getLastYieldAccumulator();
        (inputs_[17], inputs_[18]) = (bytes32(yield0), bytes32(yield1));
    }

    // ------------------------------------------------------------------------------------------------------------
    // The admin calls at their extremes
    // ------------------------------------------------------------------------------------------------------------

    /// @notice Every factory call that reaches the pair, each at the most extreme value its setter accepts in this
    /// state and at the least (the first accepted of a ladder walked from either end), plus the pause bits, a capacity
    /// model swap, the ramps and the two `nonReentrant` admin entries the pair's lock refuses inside a callback.
    function _extremeAdminCalls() internal returns (AdminCall[] memory calls_) {
        calls_ = new AdminCall[](64);
        uint256 n;
        IUniPoolPair[] memory pairs = _pairs();
        bytes[] memory c;
        c = _ladderCalls(0, pairs);
        n = _both(calls_, n, "setFees", c);
        c = _ladderCalls(1, pairs);
        n = _both(calls_, n, "setDynamicFee", c);
        c = _ladderCalls(2, pairs);
        n = _both(calls_, n, "setMakerFees", c);
        c = _ladderCalls(3, pairs);
        n = _both(calls_, n, "setUtilizationFee", c);
        c = _ladderCalls(4, pairs);
        n = _both(calls_, n, "setProtocolLoanFeePips token0", c);
        c = _ladderCalls(5, pairs);
        n = _both(calls_, n, "setProtocolLoanFeePips token1", c);
        c = _ladderCalls(6, pairs);
        n = _both(calls_, n, "setInterestRates token0", c);
        c = _ladderCalls(7, pairs);
        n = _both(calls_, n, "setInterestRates token1", c);
        c = _ladderCalls(8, pairs);
        n = _both(calls_, n, "setLendFactor token0", c);
        c = _ladderCalls(9, pairs);
        n = _both(calls_, n, "setLendFactor token1", c);
        c = _ladderCalls(10, pairs);
        n = _both(calls_, n, "setBorrowLimitBps", c);
        c = _ladderCalls(11, pairs);
        n = _both(calls_, n, "setLendBorrowBps", c);
        c = _ladderCalls(12, pairs);
        n = _both(calls_, n, "setLiquidationPenaltyBps", c);
        c = _ladderCalls(13, pairs);
        n = _both(calls_, n, "setMaxBorrowPerTickAndRange", c);
        c = _ladderCalls(14, pairs);
        n = _both(calls_, n, "setTickBuffer", c);
        c = _ladderCalls(15, pairs);
        n = _both(calls_, n, "setTickRangeSize", c);
        c = _ladderCalls(16, pairs);
        n = _both(calls_, n, "setSwapPriceToleranceBps", c);
        c = _ladderCalls(17, pairs);
        n = _both(calls_, n, "setRepegParams", c);
        c = _ladderCalls(18, pairs);
        n = _both(calls_, n, "setPriceDecay", c);
        c = _ladderCalls(19, pairs);
        n = _both(calls_, n, "setMinTokenAmount token0", c);
        c = _ladderCalls(20, pairs);
        n = _both(calls_, n, "setMinTokenAmount token1", c);
        c = _ladderCalls(21, pairs);
        n = _both(calls_, n, "setLentOrderFactor", c);
        c = _ladderCalls(22, pairs);
        n = _both(calls_, n, "setFillTicks", c);
        c = _ladderCalls(23, pairs);
        n = _both(calls_, n, "setCorrectionDelay", c);
        n = _rampCalls(calls_, n, pairs);
        n = _fixedCalls(calls_, n, pairs);
        assembly ("memory-safe") {
            mstore(calls_, n)
        }
    }

    /// @dev The ladder's most extreme accepted call and its least, as two entries.
    function _both(AdminCall[] memory calls, uint256 n, string memory name, bytes[] memory ladder)
        internal
        returns (uint256 n_)
    {
        (bytes memory high, bool highOk) = _firstAccepted(ladder, true);
        (bytes memory low, bool lowOk) = _firstAccepted(ladder, false);
        calls[n] = AdminCall({
            name: string.concat(name, " at its highest"), data: high, accepted: highOk, lockRefuses: false
        });
        calls[n + 1] =
            AdminCall({ name: string.concat(name, " at its lowest"), data: low, accepted: lowOk, lockRefuses: false });
        n_ = n + 2;
    }

    /// @dev Tries each call as the admin, outside any callback, and keeps the first the factory accepts.
    function _firstAccepted(bytes[] memory ladder, bool fromTheTop) internal returns (bytes memory data_, bool ok_) {
        for (uint256 j; j < ladder.length; ++j) {
            bytes memory data = ladder[fromTheTop ? j : ladder.length - 1 - j];
            uint256 snap = vm.snapshotState();
            (bool ok,) = address(factory).call(data);
            vm.revertToState(snap);
            if (ok) return (data, true);
        }
        data_ = ladder[0];
    }

    /// @dev One setter's ladder, its values from the largest to the smallest.
    function _ladderCalls(uint256 setter, IUniPoolPair[] memory pairs) internal view returns (bytes[] memory calls_) {
        uint256[17] memory big = [
            uint256(type(uint64).max),
            1e18,
            1e18 - 1,
            5e17,
            1e17,
            1e16,
            1e15,
            1e12,
            1e9,
            1e6,
            1e5,
            20_000,
            10_000,
            1000,
            100,
            1,
            0
        ];
        calls_ = new bytes[](big.length);
        for (uint256 j; j < big.length; ++j) {
            uint256 v = big[j];
            calls_[j] = _setterCall(setter, v, pairs);
        }
    }

    /// @dev One setter at one ladder value, each parameter clamped to its own type.
    function _setterCall(uint256 setter, uint256 v, IUniPoolPair[] memory pairs) internal view returns (bytes memory) {
        if (setter < 8) return _feeSetterCall(setter, v, pairs);
        if (setter < 16) return _loanSetterCall(setter, v, pairs);
        return _marketSetterCall(setter, v, pairs);
    }

    function _pips(uint256 v) internal pure returns (uint24 pips_) {
        pips_ = uint24(v > type(uint24).max ? type(uint24).max : v);
    }

    function _bps(uint256 v) internal pure returns (uint16 bps_) {
        bps_ = uint16(v > type(uint16).max ? type(uint16).max : v);
    }

    function _u32(uint256 v) internal pure returns (uint32 u32_) {
        u32_ = uint32(v > type(uint32).max ? type(uint32).max : v);
    }

    function _feeSetterCall(uint256 setter, uint256 v, IUniPoolPair[] memory pairs)
        internal
        view
        returns (bytes memory)
    {
        if (setter == 0) {
            return abi.encodeCall(IUniPoolFactory.setFees, (_pips(v), _pips(v), _pips(v), 0, 0, 0, 0, pairs));
        }
        if (setter == 1) return abi.encodeCall(IUniPoolFactory.setDynamicFee, (_pips(v), uint64(v), pairs));
        if (setter == 2) return abi.encodeCall(IUniPoolFactory.setMakerFees, (_pips(v), _pips(v), pairs));
        if (setter == 3) return abi.encodeCall(IUniPoolFactory.setUtilizationFee, (_pips(v), _bps(v), pairs));
        if (setter == 4) return abi.encodeCall(IUniPoolFactory.setProtocolLoanFeePips, (_pips(v), _side(true)));
        if (setter == 5) return abi.encodeCall(IUniPoolFactory.setProtocolLoanFeePips, (_pips(v), _side(false)));
        InterestParams memory rates = InterestParams({
            protocolInterestFeePips: _pips(v),
            optimalPointBps: _bps(v),
            interestRateBaseBps: _u32(v),
            interestRateOptimalBps: _u32(v),
            interestRateAddBps: _u32(v)
        });
        return abi.encodeCall(IUniPoolFactory.setInterestRates, (rates, _side(setter == 6)));
    }

    function _loanSetterCall(uint256 setter, uint256 v, IUniPoolPair[] memory pairs)
        internal
        view
        returns (bytes memory)
    {
        if (setter == 8) return abi.encodeCall(IUniPoolFactory.setLendFactor, (_u32(v), _side(true)));
        if (setter == 9) return abi.encodeCall(IUniPoolFactory.setLendFactor, (_u32(v), _side(false)));
        if (setter == 10) return abi.encodeCall(IUniPoolFactory.setBorrowLimitBps, (_bps(v), pairs));
        if (setter == 11) return abi.encodeCall(IUniPoolFactory.setLendBorrowBps, (_bps(v), pairs));
        if (setter == 12) return abi.encodeCall(IUniPoolFactory.setLiquidationPenaltyBps, (_bps(v), pairs));
        if (setter == 13) {
            return abi.encodeCall(IUniPoolFactory.setMaxBorrowPerTickAndRange, (_u32(v), _u32(v), pairs));
        }
        if (setter == 14) {
            int16 buffer = int16(uint16(v > uint16(type(int16).max) ? uint16(type(int16).max) : v));
            return abi.encodeCall(IUniPoolFactory.setTickBuffer, (buffer, pairs));
        }
        return abi.encodeCall(IUniPoolFactory.setTickRangeSize, (_bps(v), pairs));
    }

    function _marketSetterCall(uint256 setter, uint256 v, IUniPoolPair[] memory pairs)
        internal
        pure
        returns (bytes memory)
    {
        if (setter == 16) return abi.encodeCall(IUniPoolFactory.setSwapPriceToleranceBps, (_bps(v), pairs));
        if (setter == 17) {
            return abi.encodeCall(IUniPoolFactory.setRepegParams, (uint64(v), uint64(v), uint64(v), pairs));
        }
        if (setter == 18) return abi.encodeCall(IUniPoolFactory.setPriceDecay, (uint64(v), pairs));
        if (setter == 19) return abi.encodeCall(IUniPoolFactory.setMinTokenAmount, (true, uint128(v), pairs));
        if (setter == 20) return abi.encodeCall(IUniPoolFactory.setMinTokenAmount, (false, uint128(v), pairs));
        if (setter == 21) return abi.encodeCall(IUniPoolFactory.setLentOrderFactor, (_u32(v), pairs));
        if (setter == 22) return abi.encodeCall(IUniPoolFactory.setFillTicks, (0, _bps(v), pairs));
        return abi.encodeCall(IUniPoolFactory.setCorrectionDelay, (uint64(v)));
    }

    /// @dev A ramp up and a ramp down at the largest change and the longest time the ramp accepts, and the stop.
    function _rampCalls(AdminCall[] memory calls, uint256 n, IUniPoolPair[] memory pairs)
        internal
        returns (uint256 n_)
    {
        for (uint256 dir; dir < 2; ++dir) {
            (bytes memory data, bool accepted) = _firstAccepted(_rampLadder(dir == 0, pairs), true);
            calls[n++] = AdminCall({
                name: dir == 0 ? "rampAGamma up" : "rampAGamma down", data: data, accepted: accepted, lockRefuses: false
            });
        }
        bytes[] memory stop = new bytes[](1);
        stop[0] = abi.encodeCall(IUniPoolFactory.stopRampAGamma, (pairs));
        (bytes memory stopData, bool stopOk) = _firstAccepted(stop, true);
        calls[n++] = AdminCall({ name: "stopRampAGamma", data: stopData, accepted: stopOk, lockRefuses: false });
        n_ = n;
    }

    function _rampLadder(bool up, IUniPoolPair[] memory pairs) internal view returns (bytes[] memory ladder_) {
        uint64[4] memory times = [
            uint64(vm.getBlockTimestamp() + MAX_RAMP_TIME),
            uint64(vm.getBlockTimestamp() + 30 days),
            uint64(vm.getBlockTimestamp() + 2 days),
            uint64(vm.getBlockTimestamp() + 1 days)
        ];
        uint256[4] memory factors = [uint256(10), 5, 2, 1];
        ladder_ = new bytes[](16);
        for (uint256 f; f < 4; ++f) {
            (uint64 ann, uint64 gamma) = _rampTarget(up, factors[f]);
            for (uint256 t; t < 4; ++t) {
                ladder_[f * 4 + t] = abi.encodeCall(IUniPoolFactory.rampAGamma, (ann, gamma, times[t], pairs));
            }
        }
    }

    function _rampTarget(bool up, uint256 factor) internal view returns (uint64 ann_, uint64 gamma_) {
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        uint256 a = up ? uint256(ann) * factor : uint256(ann) / factor;
        uint256 g = up ? uint256(gamma) * factor : uint256(gamma) / factor;
        ann_ = uint64(a > MAX_A ? MAX_A : a < MIN_A ? MIN_A : a);
        gamma_ = uint64(g > MAX_GAMMA ? MAX_GAMMA : g < MIN_GAMMA ? MIN_GAMMA : g);
    }

    /// @dev The pause bits, the capacity model, the fee collector, and the two admin entries behind the lock.
    function _fixedCalls(AdminCall[] memory calls, uint256 n, IUniPoolPair[] memory pairs)
        internal
        returns (uint256 n_)
    {
        bytes[] memory data = _fixedCallData(pairs);
        string memory names = "pause all|pause executeFor|pause every loan door|unpause all|a new Curve capacity model|"
            "another new Curve capacity model|setFeeCollector|forceRepeg|skimSurplus";
        for (uint256 i; i < data.length; ++i) {
            bytes[] memory one = new bytes[](1);
            one[0] = data[i];
            (, bool accepted) = _firstAccepted(one, true);
            // forceRepeg and skimSurplus are nonReentrant: the lock a callback runs under refuses them
            calls[n++] = AdminCall({ name: _pick(names, i), data: data[i], accepted: accepted, lockRefuses: i >= 7 });
        }
        n_ = n;
    }

    function _fixedCallData(IUniPoolPair[] memory pairs) internal returns (bytes[] memory data_) {
        data_ = new bytes[](9);
        uint64 loanDoors = PairConstants.PAUSE_REPAY | PairConstants.PAUSE_TRANSFER_LOAN
            | PairConstants.PAUSE_LEND_COLLATERAL | PairConstants.PAUSE_UNLEND_COLLATERAL
            | PairConstants.PAUSE_MOVE_LOAN_UP | PairConstants.PAUSE_MOVE_LOAN_DOWN;
        data_[0] = abi.encodeCall(IUniPoolFactory.pause, (PairConstants.PAUSE_ALL, pairs));
        data_[1] = abi.encodeCall(IUniPoolFactory.pause, (PairConstants.PAUSE_EXECUTE_FOR, pairs));
        data_[2] = abi.encodeCall(IUniPoolFactory.pause, (loanDoors, pairs));
        data_[3] = abi.encodeCall(IUniPoolFactory.unpause, (PairConstants.PAUSE_ALL, pairs));
        _modelCallData(data_, pairs);
        data_[6] = abi.encodeCall(IUniPoolFactory.setFeeCollector, (stranger, pairs));
        data_[7] = abi.encodeCall(IUniPoolFactory.forceRepeg, (pairs));
        data_[8] = abi.encodeCall(IUniPoolFactory.skimSurplus, (pair, true, address(this), type(uint256).max));
    }

    function _modelCallData(bytes[] memory data, IUniPoolPair[] memory pairs) internal {
        data[4] = abi.encodeCall(IUniPoolFactory.setCapacityModel, (address(deployUniPoolCapacityModelCurve()), pairs));
        data[5] = abi.encodeCall(IUniPoolFactory.setCapacityModel, (address(deployUniPoolCapacityModelCurve()), pairs));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleGuardsDefaultCurveTest is UniPoolPairBatchSettledPreambleGuards {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: OnePercentGrid.TIER, curve: 4, decimals: 0, fees: 0 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleGuardsFinestGridTest is UniPoolPairBatchSettledPreambleGuards {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 17, curve: 1, decimals: 1, fees: 2 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleGuardsAllFeesTest is UniPoolPairBatchSettledPreambleGuards {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 3000, curve: 8, decimals: 2, fees: 5 });
    }
}
