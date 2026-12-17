// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    Order,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../../src/interfaces/IUniPoolPairLoanTransferCallback.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { GasBenchFixture } from "../gas/fixtures/GasBenchFixture.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { atMinTickBuffer } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { logsHash, netStorageWrites } from "../utils/StateDiff.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import {
    InterestCutDriftOracle,
    UniPoolPairFillHarness,
    deployUniPoolPairFillHarness
} from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

struct BatchCell {
    uint24 tier;
    uint8 curve;
    uint8 decimals;
    uint8 fees;
}

struct BatchOutcome {
    bool ok;
    bytes ret;
    bytes32 writes;
    uint256 slots;
    bytes32 logs;
    uint256 logCount;
    bytes32 views;
    uint256 callbacks;
    uint256 preambles;
    bytes32[] ledger;
    uint256[] tags;
    bool dueAfter;
}

/// @dev A ledger snapshot being filled: each row's value and the tag naming it ({_tagName}).
struct LedgerRows {
    bytes32[] values;
    uint256[] tags;
    uint256 k;
}

struct CallbackCall {
    uint256 at;
    address caller;
    address target;
    bytes data;
}

interface IBatchCallbackHost {
    function onLoanReceived() external;
}

contract BatchLoanReceiver is IUniPoolPairLoanTransferCallback {
    IBatchCallbackHost internal immutable HOST;
    uint256 public received;

    constructor(IBatchCallbackHost host) {
        HOST = host;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == 0x01ffc9a7 || interfaceId == type(IUniPoolPairLoanTransferCallback).interfaceId;
    }

    function uniPoolPairLoanTransferCallback(LoanId, address) external {
        ++received;
        HOST.onLoanReceived();
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata, address) external {
        ++received;
        HOST.onLoanReceived();
    }
}

abstract contract UniPoolPairBatchSettledPreambleFixture is
    GasBenchFixture,
    BackingSurplusOracle,
    InterestCutDriftOracle,
    IBatchCallbackHost
{
    uint8 internal constant K_REPAY = uint8(IUniPoolPairCore.ActionKind.REPAY);
    uint8 internal constant K_TRANSFER = uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN);
    uint8 internal constant K_LEND = uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL);
    uint8 internal constant K_UNLEND = uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL);
    uint8 internal constant K_MOVE = uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK);
    uint8 internal constant K_LENDS = uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERALS);
    uint8 internal constant K_UNLENDS = uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERALS);
    bytes4 internal constant UPDATE_STATE = bytes4(keccak256("updateState()"));
    uint256 internal constant SIGNER_KEY = 0xA11CE5;
    uint256 internal constant ACTOR_ROW = 1;
    uint256 internal constant LOAN_ROW = 2;
    uint256 internal constant ORDER_ROW = 3;
    uint256 internal constant POOL_ROW = 4;
    uint256 internal constant ACTOR_FIELDS = 11;
    uint256 internal constant LOAN_FIELDS = 11;
    uint256 internal constant ORDER_FIELDS = 10;
    uint256 internal constant POOL_FIELDS = 61;
    uint256 internal constant LOAN_LIQUIDATED = 2;

    address internal stranger = address(0x5712A);
    BatchLoanReceiver internal receiver;
    BatchCell internal cell;
    string internal cellName;
    string internal scenario;
    uint256 internal rng;
    uint256 internal callbacks;
    CallbackCall[] internal script;
    bool internal lastScriptedOk;
    bytes internal lastScriptedRet;

    function _cell() internal view virtual returns (BatchCell memory cell_);

    function setUp() public virtual override {
        super.setUp();
        // the backing oracle reads the committed ledger through the fill harness: the production pair plus views
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairFillHarness()));
        _openCell(_cell());
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = UniPoolPairFillHarness(address(pair));
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _cutDriftPair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = UniPoolPairFillHarness(address(pair));
    }

    function _openCell(BatchCell memory c) internal {
        cell = c;
        CurvePreset memory curve = CurvePresets.every()[c.curve];
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        (uint8 decimals0, uint8 decimals1) = _decimalsOf(c.decimals);
        _createPair(
            decimals0,
            decimals1,
            uint128(2_000_000 * 10 ** decimals0),
            uint128(1_000_000 * 10 ** decimals1),
            c.tier,
            atMinTickBuffer(factory, c.tier, config)
        );
        _applyFees(c.fees);
        _rates(20_000, 20_000);
        (uint256 r0, uint256 r1) = pair.getReserves();
        vm.startPrank(seeder);
        pair.lendAssets(true, uint128(r0 / 20), address(0));
        pair.lendAssets(false, uint128(r1 / 20), address(0));
        vm.stopPrank();
        receiver = new BatchLoanReceiver(this);
        cellName = string.concat(
            curve.name,
            "|tier ",
            vm.toString(uint256(c.tier)),
            "|dec ",
            vm.toString(uint256(decimals0)),
            "/",
            vm.toString(uint256(decimals1)),
            "|fees ",
            vm.toString(uint256(c.fees))
        );
    }

    function _decimalsOf(uint8 index) internal pure returns (uint8 decimals0_, uint8 decimals1_) {
        uint8[2][5] memory layouts = [[uint8(18), 18], [uint8(6), 18], [uint8(18), 6], [uint8(8), 18], [uint8(6), 6]];
        (decimals0_, decimals1_) = (layouts[index % 5][0], layouts[index % 5][1]);
    }

    function _applyFees(uint8 kind) internal {
        IUniPoolPair[] memory pairs = _pairs();
        if (kind == 1 || kind == 5) {
            (,, uint24 burnFeePips) = pair.getFeesPips();
            factory.setFees(2500, 500, burnFeePips, 0, 0, 0, 0, pairs);
        }
        if (kind == 2 || kind == 5) {
            (uint24 lpSwapFeePips,,) = pair.getFeesPips();
            factory.setDynamicFee(2 * lpSwapFeePips, 5e15, pairs);
        }
        if (kind == 3 || kind == 5) factory.setUtilizationFee(20_000, 12_000, pairs);
        if (kind == 4 || kind == 5) factory.setMakerFees(30_000, 15_000, pairs);
    }

    function _params(uint32 base) internal pure returns (InterestParams memory params_) {
        params_ = InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: 9000,
            interestRateBaseBps: base,
            interestRateOptimalBps: 1500,
            interestRateAddBps: 18_500
        });
    }

    function _side(bool isToken0) internal view returns (PairToken[] memory sides_) {
        sides_ = new PairToken[](1);
        sides_[0] = PairToken({ pair: pair, isToken0: isToken0 });
    }

    function _rates(uint32 base0, uint32 base1) internal {
        factory.setInterestRates(_params(base0), _side(true));
        factory.setInterestRates(_params(base1), _side(false));
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == 0x01ffc9a7 || interfaceId == type(IUniPoolPairRepayCallback).interfaceId
            || interfaceId == type(IUniPoolPairBorrowCallback).interfaceId;
    }

    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address to, bytes calldata) external {
        _onCallback();
        require(token.transfer(to, amount), "repay callback");
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address,
        bytes calldata
    ) external {
        _onCallback();
        require(token.transfer(to, amount + loanFee), "borrow callback");
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata) external {
        _onCallback();
    }

    function onLoanReceived() external {
        _onCallback();
    }

    function _onCallback() internal {
        ++callbacks;
        for (uint256 i; i < script.length; ++i) {
            if (script[i].at != callbacks) continue;
            if (script[i].caller != address(this)) vm.prank(script[i].caller);
            (lastScriptedOk, lastScriptedRet) = script[i].target.call(script[i].data);
        }
    }

    function _schedule(uint256 at, address caller, address target, bytes memory data) internal {
        script.push(CallbackCall({ at: at, caller: caller, target: target, data: data }));
    }

    function _clearScript() internal {
        delete script;
    }

    function _rand(uint256 n) internal returns (uint256 r_) {
        rng = uint256(keccak256(abi.encode(rng)));
        r_ = n == 0 ? 0 : rng % n;
    }

    function _scenario(string memory name) internal {
        scenario = name;
        rng = uint256(keccak256(abi.encode(cellName, name)));
        _clearScript();
    }

    function _label(string memory what) internal view returns (string memory label_) {
        label_ = string.concat(cellName, "|", scenario, "|", what);
    }

    function _exec(address who, address target, bytes memory data)
        internal
        virtual
        returns (bool ok_, bytes memory ret_)
    {
        callbacks = 0;
        if (cutDriftOn) vm.recordLogs();
        if (who != address(this)) vm.prank(who);
        (ok_, ret_) = target.call(data);
        if (cutDriftOn) _cutDriftFold(vm.getRecordedLogs());
    }

    function _delegation(Action[] memory actions) internal pure returns (Delegation memory delegation_) {
        delegation_ = Delegation({
            actions: actions, executor: address(0), nonce: 0, deadline: type(uint40).max, reusable: false
        });
    }

    function _batchCall(address signer, Action[] memory actions) internal returns (bool ok_, bytes memory ret_) {
        if (signer == vm.addr(SIGNER_KEY)) {
            Delegation memory standing = Delegation({
                actions: actions, executor: address(this), nonce: 7, deadline: type(uint40).max, reusable: true
            });
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_KEY, pair.hashDelegation(signer, standing));
            bytes[] memory signed = LoanBook.batchesFor(address(pair), standing);
            (ok_, ret_) = address(pair)
                .call(
                    abi.encodeCall(IUniPoolPairCore.executeFor, (signer, standing, abi.encodePacked(r, s, v), signed))
                );
            if (ok_) LoanBook.keepAll(address(pair), abi.decode(ret_, (bytes[])));
            return (ok_, ret_);
        }
        Delegation memory d = _delegation(actions);
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.executeFor, (signer, d, "", LoanBook.batchesFor(address(pair), d)));
        if (signer != address(this)) vm.prank(signer);
        (ok_, ret_) = address(pair).call(data);
        if (ok_) LoanBook.keepAll(address(pair), abi.decode(ret_, (bytes[])));
    }

    function _one(Action memory action) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = action;
    }

    function _asSigner(address signer, bytes memory data) internal returns (bool ok_, bytes memory ret_) {
        if (signer != address(this)) vm.prank(signer);
        (ok_, ret_) = address(pair).call(data);
    }

    function _doorCount(Action memory action) internal pure returns (uint256 count_) {
        count_ = action.kind == K_LENDS || action.kind == K_UNLENDS ? abi.decode(action.data, (LoanId[])).length : 1;
    }

    function _doorData(Action memory action, uint256 i) internal view returns (bytes memory data_) {
        if (action.kind == K_LENDS || action.kind == K_UNLENDS) {
            return _toggleData(abi.decode(action.data, (LoanId[]))[i], action.kind == K_UNLENDS);
        }
        if (action.kind == K_REPAY) {
            RepayParams memory params = abi.decode(action.data, (RepayParams));
            data_ = abi.encodeCall(IUniPoolPairCore.repay, (params, LoanBook.batchOf(address(pair), params.loanId)));
        } else if (action.kind == K_TRANSFER) {
            (LoanId loanId, address to) = abi.decode(action.data, (LoanId, address));
            data_ = abi.encodeCall(IUniPoolPairCore.transferLoan, (loanId, to, LoanBook.batchOf(address(pair), loanId)));
        } else if (action.kind == K_LEND || action.kind == K_UNLEND) {
            data_ = _toggleData(abi.decode(action.data, (LoanId)), action.kind == K_UNLEND);
        } else {
            MoveLoanTickParams memory params = abi.decode(action.data, (MoveLoanTickParams));
            data_ =
                abi.encodeCall(IUniPoolPairCore.moveLoanTick, (params, LoanBook.batchOf(address(pair), params.loanId)));
        }
    }

    function _toggleData(LoanId loanId, bool unlend) internal view returns (bytes memory data_) {
        bytes memory batch = LoanBook.batchOf(address(pair), loanId);
        data_ = unlend
            ? abi.encodeCall(IUniPoolPairCore.unlendCollateral, (loanId, batch))
            : abi.encodeCall(IUniPoolPairCore.lendCollateral, (loanId, batch));
    }

    function _keepDoor(Action memory action, bytes memory ret) internal {
        bytes memory batch;
        if (action.kind == K_REPAY) {
            (,, batch) = abi.decode(ret, (bool, uint256, bytes));
        } else if (action.kind == K_TRANSFER) {
            bytes memory moved;
            (batch, moved) = abi.decode(ret, (bytes, bytes));
            LoanBook.keep(LoanBook.BOOK, address(pair), moved);
        } else if (action.kind == K_MOVE) {
            (, batch) = abi.decode(ret, (uint128, bytes));
        } else {
            batch = abi.decode(ret, (bytes));
        }
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
    }

    function _doorCall(address signer, Action memory action) internal returns (bool ok_, bytes memory ret_) {
        ok_ = true;
        for (uint256 i; i < _doorCount(action) && ok_; ++i) {
            (ok_, ret_) = _asSigner(signer, _doorData(action, i));
            if (ok_) _keepDoor(action, ret_);
        }
        if (ok_ && action.kind == K_REPAY) {
            (bool success,,) = abi.decode(ret_, (bool, uint256, bytes));
            if (!success) {
                (ok_, ret_) = (false, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector));
            }
        }
    }

    function _door(address who, Action memory action) internal {
        for (uint256 i; i < _doorCount(action); ++i) {
            (bool ok, bytes memory ret) = _exec(who, address(pair), _doorData(action, i));
            if (ok) _keepDoor(action, ret);
        }
    }

    function _borrowOne(address who, bool isToken0, uint128 amount, int24 tick) internal returns (bool ok_) {
        bytes memory ret;
        (ok_, ret) = _exec(
            who,
            address(pair),
            abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128),address,address,bytes))",
                _borrowParams(who, isToken0, amount, tick)
            )
        );
        if (ok_) {
            (,, bytes memory batch) = abi.decode(ret, (LoanId, uint128, bytes));
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        }
    }

    function _start() internal {
        callbacks = 0;
        vm.recordLogs();
        vm.startStateDiffRecording();
    }

    function _finish(BatchOutcome memory o) internal virtual {
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _digest(o, accesses, logs);
        _cutDriftFold(logs);
    }

    function _digest(BatchOutcome memory o, Vm.AccountAccess[] memory accesses, Vm.Log[] memory logs) internal view {
        (o.writes, o.slots) = netStorageWrites(accesses);
        o.logs = logsHash(logs);
        o.logCount = logs.length;
        o.views = _viewsHash();
        o.callbacks = callbacks;
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].kind != VmSafe.AccountAccessKind.DelegateCall || accesses[i].data.length < 4) continue;
            if (bytes4(accesses[i].data) == UPDATE_STATE) ++o.preambles;
        }
    }

    function _runBatch(address signer, Action[] memory actions) internal returns (BatchOutcome memory o_) {
        _start();
        (o_.ok, o_.ret) = _batchCall(signer, actions);
        _finish(o_);
        _settle(o_, "batch", 0);
    }

    function _runSplit(address signer, Action[] memory actions) internal returns (BatchOutcome memory o_) {
        _start();
        o_.ok = true;
        for (uint256 i; i < actions.length && o_.ok; ++i) {
            if (i != 0 && pair.getPausedMask() & PairConstants.PAUSE_EXECUTE_FOR != 0) {
                (o_.ok, o_.ret) = _doorCall(signer, actions[i]);
            } else {
                (o_.ok, o_.ret) = _batchCall(signer, _one(actions[i]));
            }
            // every step of the split leaves the pair backed: the production meters, read-only
            _backed("split step", i + 1);
        }
        _finish(o_);
        _settle(o_, "split", 0);
    }

    /// @dev What a run leaves, read through production views once the recording stopped: every actor's balances and
    /// positions, every loan and order, the pool's value and fee ledger, whether a tick is left due, and the backing.
    function _settle(BatchOutcome memory o, string memory what, uint256 step) internal {
        (o.ledger, o.tags) = _ledger();
        o.dueAfter = !_nothingDueNow();
        _backed(what, step);
    }

    /// @notice {BackingSurplusOracle._check}'s three clauses, without its running extrema (a write would land in the
    /// state diff the comparison hashes): INV-CLASS, the wei-exact base identity and `S >= 0`, on both sides.
    /// @param what The run being checked.
    /// @param step The split step, zero for a whole run.
    function _backed(string memory what, uint256 step) internal view {
        _backedSide(what, step, true);
        _backedSide(what, step, false);
    }

    function _backedSide(string memory what, uint256 step, bool isT0) internal view {
        (bool classOk,,) = _invClass(isT0);
        int256 surplus = _S(isT0);
        int256 margin = _margin(isT0);
        int256 identity = _X(isT0) + (margin < 0 ? margin : int256(0));
        if (classOk && surplus == identity && surplus >= 0) return;
        // the side's dump is built in its own frame: inlined here it ran the via-IR build out of stack
        string memory at = string.concat(_label(what), step == 0 ? "" : string.concat(" ", vm.toString(step)));
        at = string.concat(at, isT0 ? " token0" : " token1", this.backingDetail(isT0));
        assertTrue(classOk, string.concat("INV-CLASS @", at));
        assertEq(surplus, identity, string.concat("base identity @", at));
        assertGe(surplus, 0, string.concat("short of backing @", at));
    }

    /// @param isT0 Whether to describe the token0 side.
    /// @return detail_ {BackingSurplusOracle._sideDetail}: every term of the backing identity.
    function backingDetail(bool isT0) external view returns (string memory detail_) {
        detail_ = _sideDetail(isT0);
    }

    function _compare(string memory what, address signer, Action[] memory actions)
        internal
        virtual
        returns (BatchOutcome memory split_, BatchOutcome memory batch_)
    {
        (split_, batch_) = this.compareInItsOwnFrame(what, signer, actions);
    }

    function compareInItsOwnFrame(string memory what, address signer, Action[] memory actions)
        external
        returns (BatchOutcome memory split_, BatchOutcome memory batch_)
    {
        require(msg.sender == address(this), "the fixture's own frame");
        uint256 root = vm.snapshotState();
        split_ = _runSplit(signer, actions);
        vm.revertToState(root);
        batch_ = _runBatch(signer, actions);
        _assertSame(_label(what), split_, batch_);
        _assertPoolNotShort(_label(what));
    }

    function _assertSame(string memory label, BatchOutcome memory split, BatchOutcome memory batch) internal pure {
        assertEq(batch.ok, split.ok, string.concat(label, ": outcome"));
        if (!split.ok) {
            assertEq(batch.ret, split.ret, string.concat(label, ": revert data"));
            assertEq(batch.slots, 0, string.concat(label, ": a reverted batch writes nothing"));
            return;
        }
        _assertSameLedger(label, split, batch);
        assertEq(batch.dueAfter, split.dueAfter, string.concat(label, ": a tick left due"));
        assertEq(batch.writes, split.writes, string.concat(label, ": storage"));
        assertEq(batch.slots, split.slots, string.concat(label, ": slots"));
        assertEq(batch.logs, split.logs, string.concat(label, ": logs"));
        assertEq(batch.logCount, split.logCount, string.concat(label, ": log count"));
        assertEq(batch.views, split.views, string.concat(label, ": views"));
        assertEq(batch.callbacks, split.callbacks, string.concat(label, ": callbacks"));
    }

    /// @dev Row by row: a ledger row the split and the batch disagree on names the actor, loan, order or pool field.
    function _assertSameLedger(string memory label, BatchOutcome memory split, BatchOutcome memory batch)
        internal
        pure
    {
        assertEq(batch.ledger.length, split.ledger.length, string.concat(label, ": ledger rows"));
        for (uint256 i; i < split.ledger.length; ++i) {
            if (batch.ledger[i] == split.ledger[i]) continue;
            uint256 tag = split.tags[i];
            string memory row = _tagName(tag);
            if (tag >> 128 == LOAN_ROW && tag & 0xffff == 0 && uint256(split.ledger[i]) == LOAN_LIQUIDATED) {
                row = string.concat(row, ": liquidated by the split, not by the batch");
            }
            assertEq(uint256(batch.ledger[i]), uint256(split.ledger[i]), string.concat(label, ": ", row));
        }
    }

    function _actors() internal view returns (address[] memory actors_) {
        actors_ = new address[](17);
        (actors_[0], actors_[1], actors_[2], actors_[3]) = (borrower, borrower2, address(this), seeder);
        (actors_[4], actors_[5], actors_[6], actors_[7]) = (lp, lp2, maker, maker2);
        (actors_[8], actors_[9], actors_[10], actors_[11]) = (taker, taker2, address(receiver), vm.addr(SIGNER_KEY));
        (actors_[12], actors_[13], actors_[14]) = (stranger, feeCollector, address(factory));
        (actors_[15], actors_[16]) = (address(pair), address(hintActor));
    }

    /// @notice Everything a run can move that is someone's money, through production views: each actor's tokens,
    /// LP and supply-token balances and supply positions, every loan (live, repaid or liquidated) and order, and the
    /// pool's value, fee ledger, supply indices and backing meters.
    /// @return values_ The rows' values.
    /// @return tags_ The rows' names ({_tagName}).
    function _ledger() internal view returns (bytes32[] memory values_, uint256[] memory tags_) {
        address[] memory actors = _actors();
        uint256 loans = LoanId.unwrap(pair.getNextLoanId());
        uint256 orders = pair.getNextOrderId();
        uint256 n = actors.length * ACTOR_FIELDS + loans * LOAN_FIELDS + orders * ORDER_FIELDS + POOL_FIELDS;
        LedgerRows memory rows = LedgerRows({ values: new bytes32[](n), tags: new uint256[](n), k: 0 });
        for (uint256 i; i < actors.length; ++i) {
            _actorRows(rows, i, actors[i]);
        }
        for (uint256 id = 1; id < loans; ++id) {
            _loanRows(rows, id);
        }
        for (uint256 id = 1; id < orders; ++id) {
            _orderRows(rows, id);
        }
        _poolRows(rows);
        _poolLedgerRows(rows);
        _backingRows(rows);
        (values_, tags_) = (rows.values, rows.tags);
        uint256 k = rows.k;
        assembly ("memory-safe") {
            mstore(values_, k)
            mstore(tags_, k)
        }
    }

    function _row(LedgerRows memory rows, uint256 kind, uint256 index, uint256 field, bytes32 value) internal pure {
        rows.values[rows.k] = value;
        rows.tags[rows.k] = (kind << 128) | (index << 16) | field;
        ++rows.k;
    }

    function _actorRows(LedgerRows memory rows, uint256 i, address who) internal view {
        (address supply0, address supply1) = pair.getSupplyTokens();
        _row(rows, ACTOR_ROW, i, 0, bytes32(token0.balanceOf(who)));
        _row(rows, ACTOR_ROW, i, 1, bytes32(token1.balanceOf(who)));
        _row(rows, ACTOR_ROW, i, 2, bytes32(lpOf(address(pair)).balanceOf(who)));
        _row(rows, ACTOR_ROW, i, 3, bytes32(supply0 == address(0) ? 0 : IERC20(supply0).balanceOf(who)));
        _row(rows, ACTOR_ROW, i, 4, bytes32(supply1 == address(0) ? 0 : IERC20(supply1).balanceOf(who)));
        _supplyRows(rows, i, who, true);
        _supplyRows(rows, i, who, false);
    }

    function _supplyRows(LedgerRows memory rows, uint256 i, address who, bool isT0) internal view {
        (uint128 raw, uint128 shares, uint256 value) = pair.getSupplyPosition(who, isT0);
        uint256 field = isT0 ? 5 : 8;
        _row(rows, ACTOR_ROW, i, field, bytes32(uint256(raw)));
        _row(rows, ACTOR_ROW, i, field + 1, bytes32(uint256(shares)));
        _row(rows, ACTOR_ROW, i, field + 2, bytes32(value));
    }

    function _loanRows(LedgerRows memory rows, uint256 id) internal view {
        // the loan's record as the book keeps it: a loan repaid in full has none, and reads as closed
        bytes memory batch = LoanBook.batchOf(address(pair), LoanId.wrap(id));
        LoanInfo memory loan = pair.getLoan(batch, LoanId.wrap(id));
        bool active = pair.getIsLoanActive(batch, LoanId.wrap(id));
        uint256 status = loan.owner == address(0) ? 0 : active ? 1 : LOAN_LIQUIDATED;
        _row(rows, LOAN_ROW, id, 0, bytes32(status));
        _row(rows, LOAN_ROW, id, 1, bytes32(uint256(uint160(loan.owner))));
        _row(rows, LOAN_ROW, id, 2, bytes32(uint256(loan.amount)));
        _row(rows, LOAN_ROW, id, 3, bytes32(uint256(loan.collateral)));
        _row(rows, LOAN_ROW, id, 4, bytes32(uint256(loan.collateralShares)));
        _row(rows, LOAN_ROW, id, 5, bytes32(uint256(loan.scaledDebt)));
        _row(rows, LOAN_ROW, id, 6, bytes32(uint256(int256(loan.tick))));
        _row(rows, LOAN_ROW, id, 7, bytes32(uint256(loan.isLent ? 1 : 0)));
        _row(rows, LOAN_ROW, id, 8, bytes32(uint256(loan.tickVersion)));
        _row(rows, LOAN_ROW, id, 9, bytes32(loan.collateralWedge));
        uint256 tickVersion = loan.owner == address(0) ? 0 : pair.getTickVersion(loan.tick, loan.isToken0);
        _row(rows, LOAN_ROW, id, 10, bytes32(tickVersion));
    }

    function _orderRows(LedgerRows memory rows, uint256 id) internal view {
        Order memory order = pair.getOrder(id);
        _row(rows, ORDER_ROW, id, 0, bytes32(uint256(uint160(order.owner))));
        _row(rows, ORDER_ROW, id, 1, bytes32(uint256(int256(order.tick))));
        _row(rows, ORDER_ROW, id, 2, bytes32(uint256(order.inputIsToken0 ? 1 : 0)));
        _row(rows, ORDER_ROW, id, 3, bytes32(uint256(order.isLent ? 1 : 0)));
        _row(rows, ORDER_ROW, id, 4, bytes32(uint256(order.bucketVersion)));
        _row(rows, ORDER_ROW, id, 5, bytes32(uint256(order.inputAmount)));
        _row(rows, ORDER_ROW, id, 6, bytes32(uint256(order.entryFactor)));
        _row(rows, ORDER_ROW, id, 7, bytes32(uint256(order.entryScale)));
        _row(rows, ORDER_ROW, id, 8, bytes32(uint256(order.inputShares)));
        _row(rows, ORDER_ROW, id, 9, bytes32(order.yieldAccEntry));
    }

    /// @dev The pool's value: reserves, the curve (A, gamma, price scale, `D`), the oracle and virtual price, the LP
    /// supply, the fees, the supply indices and the multipliers (pool fields 0 to 21).
    function _poolRows(LedgerRows memory rows) internal view {
        {
            (uint256 r0, uint256 r1) = pair.getReserves();
            _row(rows, POOL_ROW, 0, 0, bytes32(r0));
            _row(rows, POOL_ROW, 0, 1, bytes32(r1));
        }
        {
            (uint64 ann, uint64 gamma, uint256 priceScale, uint256 invariantD,,) = pair.getCurveParams();
            _row(rows, POOL_ROW, 0, 2, bytes32(uint256(ann)));
            _row(rows, POOL_ROW, 0, 3, bytes32(uint256(gamma)));
            _row(rows, POOL_ROW, 0, 4, bytes32(priceScale));
            _row(rows, POOL_ROW, 0, 5, bytes32(invariantD));
        }
        _oracleRows(rows);
        _row(rows, POOL_ROW, 0, 11, bytes32(pair.getLPSupply()));
        {
            (uint256 fee0, uint256 fee1) = pair.getAccumulatedProtocolFees();
            _row(rows, POOL_ROW, 0, 12, bytes32(fee0));
            _row(rows, POOL_ROW, 0, 13, bytes32(fee1));
        }
        _row(rows, POOL_ROW, 0, 14, bytes32(pair.getRealizedFeeReserve(true)));
        _row(rows, POOL_ROW, 0, 15, bytes32(pair.getRealizedFeeReserve(false)));
        {
            (uint256 yield0, uint256 yield1) = pair.getLastYieldAccumulator();
            _row(rows, POOL_ROW, 0, 16, bytes32(yield0));
            _row(rows, POOL_ROW, 0, 17, bytes32(yield1));
        }
        _row(rows, POOL_ROW, 0, 18, bytes32(pair.getInterestMultiplier0()));
        _row(rows, POOL_ROW, 0, 19, bytes32(pair.getInterestMultiplier1()));
        _row(rows, POOL_ROW, 0, 20, bytes32(pair.getTotalBorrowed0()));
        _row(rows, POOL_ROW, 0, 21, bytes32(pair.getTotalBorrowed1()));
    }

    function _oracleRows(LedgerRows memory rows) internal view {
        (uint256 priceOracle, uint256 lastPrices, uint64 priceTimestamp, uint256 xcpProfit, uint256 virtualPrice) =
            pair.getOracleState();
        _row(rows, POOL_ROW, 0, 6, bytes32(priceOracle));
        _row(rows, POOL_ROW, 0, 7, bytes32(lastPrices));
        _row(rows, POOL_ROW, 0, 8, bytes32(uint256(priceTimestamp)));
        _row(rows, POOL_ROW, 0, 9, bytes32(xcpProfit));
        _row(rows, POOL_ROW, 0, 10, bytes32(virtualPrice));
    }

    /// @dev Each side's ledger: the escrows, the fronted yield, the rounding surplus, the payout bases, the free
    /// reserve and the balance (pool fields 22 to 47), then the band, the loan floors, the pause mask and the mint
    /// basis (48 to 54).
    function _poolLedgerRows(LedgerRows memory rows) internal view {
        _sideRows(rows, true);
        _sideRows(rows, false);
        {
            (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
            _row(rows, POOL_ROW, 0, 48, bytes32(priceBuy));
            _row(rows, POOL_ROW, 0, 49, bytes32(priceSell));
        }
        _row(rows, POOL_ROW, 0, 50, bytes32(uint256(int256(pair.getLowestTick0()))));
        _row(rows, POOL_ROW, 0, 51, bytes32(uint256(int256(pair.getLowestTick1()))));
        _row(rows, POOL_ROW, 0, 52, bytes32(uint256(pair.getPausedMask())));
        (uint256 basis0, uint256 basis1) = pair.getMintBasis();
        _row(rows, POOL_ROW, 0, 53, bytes32(basis0));
        _row(rows, POOL_ROW, 0, 54, bytes32(basis1));
    }

    function _sideRows(LedgerRows memory rows, bool isT0) internal view {
        uint256 base = isT0 ? 22 : 35;
        {
            (uint128 order, uint128 collateral, uint128 supply, uint128 lentOrder, uint128 lentCollat, uint256 claims) =
                pair.getSideLedger(isT0);
            _row(rows, POOL_ROW, 0, base, bytes32(uint256(order)));
            _row(rows, POOL_ROW, 0, base + 1, bytes32(uint256(collateral)));
            _row(rows, POOL_ROW, 0, base + 2, bytes32(uint256(supply)));
            _row(rows, POOL_ROW, 0, base + 3, bytes32(uint256(lentOrder)));
            _row(rows, POOL_ROW, 0, base + 4, bytes32(uint256(lentCollat)));
            _row(rows, POOL_ROW, 0, base + 5, bytes32(claims));
        }
        _row(rows, POOL_ROW, 0, base + 6, bytes32(uint256(int256(pair.getFrontedYield(isT0)))));
        {
            (int256 ownerless, uint256 skimmable) = pair.getRoundingSurplus(isT0);
            _row(rows, POOL_ROW, 0, base + 7, bytes32(uint256(ownerless)));
            _row(rows, POOL_ROW, 0, base + 8, bytes32(skimmable));
        }
        {
            (uint256 orderBase, uint256 exitBase) = pair.getEscrowPayoutBase(isT0);
            _row(rows, POOL_ROW, 0, base + 9, bytes32(orderBase));
            _row(rows, POOL_ROW, 0, base + 10, bytes32(exitBase));
        }
        _row(rows, POOL_ROW, 0, base + 11, bytes32(pair.getFreeReserve(isT0)));
        _row(rows, POOL_ROW, 0, base + 12, bytes32((isT0 ? token0 : token1).balanceOf(address(pair))));
    }

    /// @dev The backing meters of {BackingSurplusOracle}: `S`, `X` and the margin, per side (pool fields 55 to 60).
    function _backingRows(LedgerRows memory rows) internal view {
        _row(rows, POOL_ROW, 0, 55, bytes32(uint256(_S(true))));
        _row(rows, POOL_ROW, 0, 56, bytes32(uint256(_S(false))));
        _row(rows, POOL_ROW, 0, 57, bytes32(uint256(_X(true))));
        _row(rows, POOL_ROW, 0, 58, bytes32(uint256(_X(false))));
        _row(rows, POOL_ROW, 0, 59, bytes32(uint256(_margin(true))));
        _row(rows, POOL_ROW, 0, 60, bytes32(uint256(_margin(false))));
    }

    /// @param tag A ledger row's tag ({_row}).
    /// @return name_ The row, in words.
    function _tagName(uint256 tag) internal pure returns (string memory name_) {
        uint256 kind = tag >> 128;
        uint256 index = (tag >> 16) & type(uint112).max;
        uint256 field = tag & 0xffff;
        if (kind == ACTOR_ROW) {
            return string.concat(
                _pick(
                    "borrower|borrower2|the test|seeder|lp|lp2|maker|maker2|taker|taker2|receiver|signer|stranger|"
                    "fee collector|factory|pair|hint actor",
                    index
                ),
                " ",
                _pick(
                    "token0|token1|LP|supply token0|supply token1|raw supply0|supply shares0|supply value0|raw supply1|"
                    "supply shares1|supply value1",
                    field
                )
            );
        }
        if (kind == LOAN_ROW) {
            return string.concat(
                "loan ",
                vm.toString(index),
                " ",
                _pick(
                    "status (0 closed, 1 live, 2 liquidated)|owner|amount|collateral|collateral shares|scaled debt|tick|"
                    "lent|tick version|collateral wedge|its tick's version",
                    field
                )
            );
        }
        if (kind == ORDER_ROW) {
            return string.concat(
                "order ",
                vm.toString(index),
                " ",
                _pick(
                    "owner|tick|input is token0|lent|bucket version|input amount|entry factor|entry scale|input shares|"
                    "yield accumulator at entry",
                    field
                )
            );
        }
        name_ = string.concat("pool field ", vm.toString(field), " (", _poolFieldName(field), ")");
    }

    function _poolFieldName(uint256 field) internal pure returns (string memory name_) {
        if (field < 22) {
            return _pick(
                "reserve0|reserve1|A|gamma|price scale|D|price oracle|last prices|price timestamp|xcp profit|"
                "virtual price|LP supply|protocol fees0|protocol fees1|realized fee reserve0|realized fee reserve1|"
                "supply index0|supply index1|multiplier0|multiplier1|total borrowed0|total borrowed1",
                field
            );
        }
        if (field < 48) {
            string memory side = _pick(
                "order balance|collateral balance|supply balance|lent order total|lent collateral total|"
                "fill claims owed|fronted yield|ownerless rounding|skimmable rounding|order payout base|"
                "exit payout base|free reserve|pair's balance",
                (field - 22) % 13
            );
            return string.concat(side, field < 35 ? " (token0 side)" : " (token1 side)");
        }
        name_ = _pick(
            "price buy|price sell|lowest tick0|lowest tick1|pause mask|mint basis0|mint basis1|S0|S1|X0|X1|margin0|"
            "margin1",
            field - 48
        );
    }

    /// @param list Names separated by `|`.
    /// @param index The name's position.
    /// @return item_ The `index`-th name.
    function _pick(string memory list, uint256 index) internal pure returns (string memory item_) {
        bytes memory text = bytes(list);
        uint256 start;
        uint256 seen;
        for (uint256 i; i <= text.length; ++i) {
            if (i != text.length && text[i] != "|") continue;
            if (seen == index) {
                bytes memory item = new bytes(i - start);
                for (uint256 j; j < item.length; ++j) {
                    item[j] = text[start + j];
                }
                return string(item);
            }
            (start, seen) = (i + 1, seen + 1);
        }
    }

    function _viewsHash() internal view returns (bytes32 hash_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        hash_ = keccak256(
            abi.encode(r0, r1, priceBuy, priceSell, pair.getInterestMultiplier0(), pair.getInterestMultiplier1())
        );
        hash_ = keccak256(
            abi.encode(
                hash_,
                pair.getTotalBorrowed0(),
                pair.getTotalBorrowed1(),
                pair.getLowestTick0(),
                pair.getLowestTick1(),
                pair.getPausedMask()
            )
        );
        hash_ = keccak256(abi.encode(hash_, pair.getFrontedYield(true), pair.getFrontedYield(false)));
        uint256 next = LoanId.unwrap(pair.getNextLoanId());
        for (uint256 id = 1; id < next; ++id) {
            bytes memory batch = LoanBook.batchOf(address(pair), LoanId.wrap(id));
            hash_ = keccak256(
                abi.encode(hash_, pair.getLoan(batch, LoanId.wrap(id)), pair.getIsLoanActive(batch, LoanId.wrap(id)))
            );
        }
    }

    /// @notice The method signatures of a src contract as THIS build compiled it, whatever the profile's `out`
    /// directory: the artifact is found by the creation code itself, then checked against it, so an artifact left
    /// over from another build fails loudly instead of handing over an old ABI.
    /// @param name `UniPoolPair`, `UniPoolPairViews` or `UniPoolFactory`.
    /// @return signatures_ The artifact's method signatures, each dispatched by a freshly deployed instance.
    function _abiOf(string memory name) internal returns (string[] memory signatures_) {
        bytes32 key = keccak256(bytes(name));
        bytes memory creation;
        address deployed;
        if (key == keccak256("UniPoolPair")) {
            (creation, deployed) =
            (type(UniPoolPair).creationCode, address(new UniPoolPair(address(new UniPoolPairViews()))));
        } else if (key == keccak256("UniPoolFactory")) {
            (creation, deployed) = (type(UniPoolFactory).creationCode, address(new UniPoolFactory()));
        } else {
            require(key == keccak256("UniPoolPairViews"), "an artifact the fixture knows");
            (creation, deployed) = (type(UniPoolPairViews).creationCode, address(new UniPoolPairViews()));
        }
        signatures_ = BuildArtifact.signatures(creation, deployed.code);
    }

    function _ticksPerPercent() internal view returns (int24 ticks_) {
        ticks_ = cell.tier >= 10_000 ? int24(1) : int24(int256(uint256(10_000 / cell.tier)));
    }

    function _room(bool isToken0, int24 tick) internal view returns (uint256 room_) {
        try pair.getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = onTick < inRange ? onTick : inRange;
        } catch { }
    }

    function _minAmount(bool isToken0) internal view returns (uint128 min_) {
        (uint128 min0, uint128 min1) = pair.getMinTokenAmounts();
        min_ = isToken0 ? min0 : min1;
    }

    function _usualAmount(bool isToken0) internal view returns (uint128 amount_) {
        (uint256 r0, uint256 r1) = pair.getReserves();
        amount_ = uint128((isToken0 ? r0 : r1) / 2000);
    }

    function _roomyOffset(bool isToken0, int16 wanted, uint256 parts) internal returns (int16 offset_, uint128 each_) {
        int16[9] memory tries = [wanted, wanted / 2, wanted / 4, int16(3), int16(1), wanted * 2, wanted * 4, 30, 0];
        uint128 floor = 4 * _minAmount(isToken0);
        for (uint256 i; i < tries.length; ++i) {
            if (tries[i] < 0) continue;
            offset_ = tries[i];
            int24 first = _liquidationTick(isToken0, offset_);
            uint256 room = _room(isToken0, first);
            uint256 room2 = _room(isToken0, first + int24(int256(parts)));
            room = (room < room2 ? room : room2) / (2 * parts);
            uint256 want = _usualAmount(isToken0);
            each_ = uint128(want < room ? want : room);
            if (each_ >= floor) return (offset_, each_);
        }
        each_ = 0;
    }

    function _borrowMany(address who, bool isToken0, LoanParams[] memory loans)
        internal
        returns (LoanId[] memory ids_)
    {
        (bool ok, bytes memory ret) = _exec(
            who,
            address(pair),
            abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                BorrowMultipleParams({ isToken0: isToken0, loanParams: loans, owner: who, to: who, callbackData: "" })
            )
        );
        if (ok) {
            bytes memory batch;
            (ids_,, batch) = abi.decode(ret, (LoanId[], uint128, bytes));
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        }
    }

    function _ladder(address who, bool isToken0, uint256 n, int16 wanted, uint256 perTick)
        internal
        returns (LoanId[] memory ids_)
    {
        (int16 offset, uint128 each) = _roomyOffset(isToken0, wanted, n / perTick + 1);
        if (each == 0) return ids_;
        int24 first = _liquidationTick(isToken0, offset);
        LoanParams[] memory loans = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            loans[i] = LoanParams({
                amountOut: each, liquidationTick: first + int24(int256(i / perTick)), maxCollateralIn: type(uint128).max
            });
        }
        ids_ = _borrowMany(who, isToken0, loans);
    }

    function _deadline() internal view returns (uint40 deadline_) {
        deadline_ = uint40(vm.getBlockTimestamp() + 1 days);
    }

    function _repay(LoanId loanId, uint128 amount, bool requireCash) internal view returns (Action memory action_) {
        action_ = Action({
            kind: K_REPAY,
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: address(0),
                    deadline: _deadline(),
                    requireCash: requireCash,
                    callbackData: ""
                })
            )
        });
    }

    function _repayPart(LoanId loanId, uint8 how, bool requireCash) internal view returns (Action memory action_) {
        uint128 amount = pair.getLoan(loanId).amount;
        if (how == 1) amount /= 2;
        else if (how == 2) amount /= 3;
        action_ = _repay(loanId, amount, requireCash);
    }

    function _repays(LoanId[] memory ids, uint8 how, bool requireCash)
        internal
        view
        returns (Action[] memory actions_)
    {
        actions_ = new Action[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            actions_[i] = _repayPart(ids[i], how, requireCash);
        }
    }

    function _transfer(LoanId loanId, address to) internal pure returns (Action memory action_) {
        action_ = Action({ kind: K_TRANSFER, data: abi.encode(loanId, to) });
    }

    function _toggle(LoanId loanId) internal view returns (Action memory action_) {
        action_ = Action({ kind: pair.getLoan(loanId).isLent ? K_UNLEND : K_LEND, data: abi.encode(loanId) });
    }

    function _toggles(LoanId[] memory ids, bool unlend) internal pure returns (Action memory action_) {
        action_ = Action({ kind: unlend ? K_UNLENDS : K_LENDS, data: abi.encode(ids) });
    }

    function _move(LoanId loanId, int24 tick) internal pure returns (Action memory action_) {
        action_ = Action({
            kind: K_MOVE,
            data: abi.encode(
                MoveLoanTickParams({
                    loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
                })
            )
        });
    }

    function _reversed(LoanId[] memory ids) internal pure returns (LoanId[] memory reversed_) {
        reversed_ = new LoanId[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            reversed_[i] = ids[ids.length - 1 - i];
        }
    }

    function _join(Action[] memory a, Action[] memory b) internal pure returns (Action[] memory joined_) {
        joined_ = new Action[](a.length + b.length);
        for (uint256 i; i < a.length; ++i) {
            joined_[i] = a[i];
        }
        for (uint256 i; i < b.length; ++i) {
            joined_[a.length + i] = b[i];
        }
    }

    function _lowestAdmittedTick(LoanId loanId) internal returns (int24 tick_) {
        LoanInfo memory loan = pair.getLoan(loanId);
        int24 strict = _liquidationTick(loan.isToken0, 0);
        for (int24 t = strict - 2; t < strict + 4; ++t) {
            if (t == loan.tick) continue;
            uint256 snap = vm.snapshotState();
            (bool ok,) = _asSigner(
                loan.owner,
                abi.encodeCall(
                    IUniPoolPairCore.moveLoanTick,
                    (
                        MoveLoanTickParams({
                            loanId: loanId,
                            tick: t,
                            maxCollateralIn: type(uint128).max,
                            to: address(0),
                            callbackData: ""
                        }),
                        LoanBook.batchOf(address(pair), loanId)
                    )
                )
            );
            vm.revertToState(snap);
            if (ok) return t;
        }
        tick_ = type(int24).min;
    }

    function _frontedSlot(bool isToken0) internal returns (bytes32 slot_) {
        vm.record();
        pair.getFrontedYield(isToken0);
        (bytes32[] memory fronted,) = vm.accesses(address(pair));
        vm.record();
        if (isToken0) pair.getTotalBorrowed0();
        else pair.getTotalBorrowed1();
        (bytes32[] memory borrowed,) = vm.accesses(address(pair));
        for (uint256 i; i < fronted.length; ++i) {
            for (uint256 j; j < borrowed.length; ++j) {
                if (fronted[i] == borrowed[j]) return fronted[i];
            }
        }
        revert("fronted slot");
    }

    function _storeFront(bool isToken0, uint256 divisor) internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        bytes32 slot = _frontedSlot(isToken0);
        uint256 word = uint256(vm.load(address(pair), slot));
        uint256 fronted = (isToken0 ? r0 : r1) / divisor;
        vm.store(address(pair), slot, bytes32((word & type(uint128).max) | (fronted << 128)));
    }

    function _bandSlot() internal returns (bytes32 buy_) {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        vm.record();
        pair.getPriceBand();
        (bytes32[] memory reads,) = vm.accesses(address(pair));
        for (uint256 i; i < reads.length; ++i) {
            bytes32 next = bytes32(uint256(reads[i]) + 1);
            if (uint256(vm.load(address(pair), reads[i])) != priceBuy) continue;
            if (uint256(vm.load(address(pair), next)) != priceSell) continue;
            return reads[i];
        }
        revert("band slot");
    }

    function _storeBand(uint256 priceBuy, uint256 priceSell) internal {
        bytes32 slot = _bandSlot();
        vm.store(address(pair), slot, bytes32(priceBuy));
        vm.store(address(pair), bytes32(uint256(slot) + 1), bytes32(priceSell));
    }

    function _swapIn(address who, bool isToken0Out, uint128 amountIn) internal returns (bool ok_) {
        (ok_,) = _exec(
            who,
            address(pair),
            abi.encodeWithSignature(
                "swap((uint128,uint128,bool,address,bytes))",
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: who, callBackData: "" })
            )
        );
    }

    function _liveOf(address who) internal view returns (LoanId[] memory ids_) {
        LoanId[] memory all = OwnedLoans.ids(pair, who);
        uint256 n;
        for (uint256 i; i < all.length; ++i) {
            if (pair.getIsLoanActive(all[i])) all[n++] = all[i];
        }
        ids_ = new LoanId[](n);
        for (uint256 i; i < n; ++i) {
            ids_[i] = all[i];
        }
    }

    function _nothingDueNow() internal returns (bool nothing_) {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory ret) =
            address(pair).call(abi.encodeWithSignature("liquidate(uint256)", type(uint256).max));
        vm.revertToState(snap);
        if (!ok) return false;
        LiquidationResult memory r = abi.decode(ret, (LiquidationResult));
        nothing_ = r.liquidatedTicks0 + r.liquidatedTicks1 == 0 && !r.parked0 && !r.parked1;
    }

    function _multiplierSlot(bool isToken0) internal returns (bytes32 slot_, uint256 word_) {
        uint256 multiplier = isToken0 ? pair.getInterestMultiplier0() : pair.getInterestMultiplier1();
        vm.record();
        if (isToken0) pair.getInterestMultiplier0();
        else pair.getInterestMultiplier1();
        (bytes32[] memory reads,) = vm.accesses(address(pair));
        for (uint256 i; i < reads.length; ++i) {
            word_ = uint256(vm.load(address(pair), reads[i]));
            if (word_ & type(uint184).max == multiplier) return (reads[i], word_);
        }
        revert("multiplier slot");
    }

    function _toTheEdge(bool isToken0) internal {
        if ((isToken0 ? pair.getLowestTick0() : pair.getLowestTick1()) == type(int24).max) return;
        if (!_nothingDueNow()) return;
        (bytes32 slot, uint256 word) = _multiplierSlot(isToken0);
        uint256 high = word & ~uint256(type(uint184).max);
        uint256 lo = word & type(uint184).max;
        uint256 hi = 2 * lo;
        vm.store(address(pair), slot, bytes32(high | hi));
        if (_nothingDueNow()) {
            vm.store(address(pair), slot, bytes32(word));
            return;
        }
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.store(address(pair), slot, bytes32(high | mid));
            if (_nothingDueNow()) lo = mid;
            else hi = mid;
        }
        vm.store(address(pair), slot, bytes32(high | lo));
    }

    function _bothSidesToTheEdge() internal {
        _warp(60);
        pair.updateState();
        _toTheEdge(true);
        _toTheEdge(false);
        assertTrue(_nothingDueNow(), _label("nothing is due at the edge"));
    }

    function _age() internal {
        _warp(1 days + 1);
        pair.updateState();
    }

    function _warp(uint256 elapsed) internal {
        vm.warp(vm.getBlockTimestamp() + elapsed);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _hosted(LoanId[] memory ids) internal virtual returns (bool hosted_) {
        hosted_ = ids.length != 0;
        assertTrue(hosted_, _label("the cell hosts the scenario's loans"));
    }
}
