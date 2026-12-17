// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm, console } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairCreationConfig,
    RepayParams,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { borrowRoom } from "../utils/MatrixReach.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import {
    DefaultPairConfig,
    ceilingCurvePairCreationConfig,
    defaultPairCreationConfig,
    unguardedCeilingCurvePairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

/// @notice One exit call's before/after frame, carried as a struct because the per-call oracles need eight
/// operands and passing them positionally blows the stack in {SupplyShareHandler._exit}.
/// @param who The supplier the exit is pranked as (also the transfer recipient — the exit pays `msg.sender`).
/// @param isToken0 Whether the withdrawn side is token0.
/// @param requested The share count passed to `unlendShares` (the burn must land on exactly it).
/// @param rawBefore The position's principal before the call.
/// @param sharesBefore The position's shares before the call.
/// @param balBefore The supplier's ERC-20 balance before the call — the MONEY anchor.
/// @param withdrawn The call's `withdrawn_` return.
/// @param debited The call's `amount_` return.
struct ExitFrame {
    address who;
    bool isToken0;
    uint128 requested;
    uint128 rawBefore;
    uint128 sharesBefore;
    uint256 balBefore;
    uint256 withdrawn;
    uint128 debited;
}

/// @notice The operands of one sliced-vs-single differential probe, kept so a failure names the wei instead of just
/// saying "false". Written to handler storage only AFTER the discarded path has been rolled back.
/// @param who The supplier whose position both paths start from.
/// @param isToken0 Whether the probed side is token0.
/// @param rawStart The position's principal at the shared starting state.
/// @param sharesStart The position's shares at the shared starting state.
/// @param valueStart The position's production valuation at the shared starting state — the absolute ceiling.
/// @param index The supply index both paths priced at (checked equal at entry and after each path).
/// @param a The first slice's named UNDERLYING amount.
/// @param b The second slice's named UNDERLYING amount (bound off the MID-position's valuation).
/// @param cashSliced Cash the two slices paid in total, read from the supplier's WALLET.
/// @param rawSliced Principal the two slices released in total.
/// @param sharesSliced Shares the two slices burned in total.
/// @param leftSliced The position's valuation after the sliced path.
/// @param cashOne Cash the single `unlendAssets(a + b)` paid, read from the supplier's WALLET.
/// @param rawOne Principal the single call released.
/// @param sharesOne Shares the single call burned.
/// @param leftOne The position's valuation after the single call.
struct ProbeFrame {
    address who;
    bool isToken0;
    uint128 rawStart;
    uint128 sharesStart;
    uint256 valueStart;
    uint256 index;
    uint128 a;
    uint128 b;
    uint256 cashSliced;
    uint256 rawSliced;
    uint256 sharesSliced;
    uint256 leftSliced;
    uint256 cashOne;
    uint256 rawOne;
    uint256 sharesOne;
    uint256 leftOne;
}

/// @title Randomized-op handler for the supply share-accounting suite: several DISTINCT supplier personas driving
/// {UniPoolPairSupply.lendAssets}/`unlendShares` against a live borrow/repay/swap/order background, plus an atomic
/// two-path differential probe for the slicing property.
/// @notice Three things about this handler are load-bearing and must not be "simplified" away.
///
///  1. SEVERAL PERSONAS. Every pre-existing invariant handler in this repo lends AS ITSELF
///     ({CapInvariantHandler}, `LenderProtectionHandler`), so no campaign has ever exercised a PER-ACCOUNT supply
///     property. The personas also own the LOANS, because the second — and only other — writer of a supply
///     position ({UniPoolPairRepay}'s re-home → {UniPoolPairSupply._creditSupplyPosition}) keys on
///     `loan.owner`; a handler that borrows for itself can never credit a tracked key that way.
///
///  2. SLICE-SIZED EXIT SEEDS. `LenderProtectionHandler` unlends `bound(amtSeed, 1, 400e18)` — an ABSOLUTE amount,
///     which trips `require(amount <= pos.raw)` ({UniPoolPairSupply} :92) on nearly every call, so positions are
///     never actually walked down. Every exit here is sized off the LIVE `pos.raw` read through
///     {IUniPoolPairViews.getSupplyPosition}, so "many partial withdrawals" is a regime the campaign reaches.
///
///  3. NO `assert*` IN THIS CONTRACT. The suite runs at `invariant.fail-on-revert = false` (as
///     {UniPoolPairCapInvariantTest} does — admission's parked fence, its all-or-nothing lend budget and the exit's
///     two exit gates are DESIGNED reverts and are frequent). forge-std 1.11.0's `assertEq` is `internal pure` and
///     calls the REVERTING `vm.assertEq` cheatcode without ever reaching {StdAssertions.fail}, the only writer of
///     the sticky `failed` flag — so a handler-side assertion would revert the handler call and the runner would
///     silently DISCARD it. Violations are therefore LATCHED here and asserted from the `invariant_*` functions, in
///     the test contract's frame, where a revert IS a failure.
contract SupplyShareHandler is Test {
    uint256 internal constant WAD = 1e18;

    uint8 internal constant LEG_NONE = 0;
    uint8 internal constant LEG_LEND = 1;
    uint8 internal constant LEG_UNLEND = 2;
    uint8 internal constant LEG_REPAY = 3;
    uint8 internal constant LEG_PROBE = 4;

    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal ip;
    MockERC20 internal token0;
    MockERC20 internal token1;
    TickGrid internal grid;

    address[] internal suppliers;
    LoanId[] internal loans;
    uint256[] internal orderIds;

    /// @notice Σ `Supplied.shares` per (supplier, side) — the credit ledger, read from the EVENT STREAM.
    /// @dev Deliberately NOT a position delta: a before/after read of `pos.shares` would net a credit against a burn
    /// inside one call and is anyway a tautology against the storage it is meant to cross-check. `Supplied` is
    /// emitted at the SINGLE credit site ({UniPoolPairSupply._creditSupplyPosition} :142) shared by `lend` and the
    /// repay re-home, so the stream is complete by construction.
    mapping(address => mapping(bool => uint256)) public creditedShares;
    /// @notice Σ `Unsupplied.shares` per (supplier, side) — the burn ledger, same stream.
    mapping(address => mapping(bool => uint256)) public burnedShares;
    /// @notice Σ of the supplier's ERC-20 BALANCE DELTA across each successful exit — the money that actually
    /// moved, not the number the pair reported moving.
    mapping(address => mapping(bool => uint256)) public paidOut;
    /// @notice Σ `Unsupplied.paid` per (supplier, side) — what the pair SAID it paid. Asserted equal to `paidOut`.
    mapping(address => mapping(bool => uint256)) public paidReported;

    bool public sawPayoutMissedTheSupplier;
    bool public sawPayoutNotShareValued;
    bool public sawPrincipalDebitMismatch;
    bool public sawBurnNotExactlyRequested;
    bool public sawPrincipalDebitBelowShareBacking;
    bool public sawLendPulledMoreThanOffered;
    bool public sawLendCreditMismatch;
    bool public sawGatedExitMovedMoney;
    bool public sawSlicingBurnsFewerShares;
    bool public sawSlicingReleasesLessPrincipal;
    bool public sawProbePaidOtherThanNamed;
    bool public sawSlicingHeldValueGain;
    bool public sawPathOutdrawsEntitlement;
    bool public sawProbeSnapshotLost;

    uint256 public numLendOk;
    uint256 public numLendGated;
    uint256 public numUnlendOk;
    uint256 public numLentExitGated;
    uint256 public numOneShareExit;
    uint256 public numBorrow;
    uint256 public numRepay;
    uint256 public numSwap;
    uint256 public numPlace;
    uint256 public numCancel;
    uint256 public numFill;
    uint256 public numCollatToggle;
    /// @notice Loans that reached the LENT-collateral state through the borrow handlers' own opt-in (as opposed to
    /// {h_lendCollateral} finding them later) — the ladder setup {h_borrowLadder} exists for.
    uint256 public numLendCollatOnBorrow;
    uint256 public numSuppliedEvents;
    uint256 public numRehomeCredits;
    uint256 public numZeroShareCredits;
    uint256 public numProbeLive;
    uint256 public numProbeVoid;
    uint256 public numProbeSkipped;
    uint256 public numProbeSeeded;
    uint256 public numProbeSingleGated;
    uint256 public numStrictSharesGap;
    uint256 public numStrictRawGap;
    uint256 public numStrictHeldGap;
    uint256 public maxRawPerShareWad;
    uint256 public maxSupplyIndex0;
    uint256 public maxSupplyIndex1;
    uint256 public numStabilized;

    /// @notice Whether every action settles pending liquidations FIRST, so a probe is never measured across a
    /// liquidation its own preamble committed.
    bool public stabilizeFirst;

    // The counters above are per-RUN and there is no campaign-wide accumulator, deliberately: the fuzzer reverts
    // the whole state DB between runs, so the only channel that spans a campaign is one OUTSIDE the EVM, and this
    // file's four invariant functions plus its eight directed tests all run in the SAME process off the SAME
    // `setUp`. Every one of those twelve `setUp` calls would have to zero such an accumulator, and forge schedules
    // the twelve concurrently — so the zeroing races the reading and the totals belong to no single campaign.
    // The non-vacuity floor therefore lives in
    // {UniPoolPairSupplyShareAccountingInvariantTest.test_theSlicingProbeSeparatesTheTwoPathsOnADeterministicWalk},
    // which drives the probe on purpose and cannot flake; `afterInvariant` PRINTS these and asserts nothing on them.

    uint8 internal _legKind;
    bool internal _legOk;
    ProbeFrame internal _probe;

    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1) {
        pair = harness;
        ip = IUniPoolPair(address(harness));
        token0 = mockToken0;
        token1 = mockToken1;
        (uint64 lnBase,,, uint16 rangeSize) = ip.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);

        suppliers.push(address(0x5A11));
        suppliers.push(address(0x5A12));
        suppliers.push(address(0x5A13));
        for (uint256 i = 0; i < suppliers.length; i++) {
            token0.mint(suppliers[i], 1e30);
            token1.mint(suppliers[i], 1e30);
            vm.prank(suppliers[i]);
            token0.approve(address(pair), type(uint256).max);
            vm.prank(suppliers[i]);
            token1.approve(address(pair), type(uint256).max);
        }
    }

    /* ─────────────────────────── bookkeeping
    ─────────────────────────── */

    /// @notice Settle pending liquidations, reset the per-leg flags, then arm the log capture for the leg.
    modifier act() {
        _pre();
        _;
        _post();
    }

    function _pre() internal {
        if (stabilizeFirst) {
            // attribute the liquidation to ITSELF: after this the entry preambles have nothing left to settle, so a
            // probe measures its own two paths and not a backlog one of them happened to drain
            (bool ok,) = address(pair).call(abi.encodeWithSignature("liquidate()"));
            if (ok) numStabilized++;
        }
        _legKind = LEG_NONE;
        _legOk = true;
        vm.recordLogs();
    }

    function _post() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // a leg that REVERTED persisted nothing, so nothing in the buffer may be booked: the cheatcode log buffer is
        // not EVM state and is not unwound by the revert of an inner frame. Dropping the whole buffer on a failed
        // leg is exact here because every action wraps at most ONE supply-touching pair call.
        if (_legOk) _drainSupplyLogs(logs);
        _record();
    }

    function _drainSupplyLogs(Vm.Log[] memory logs) internal {
        // scan EXHAUSTIVELY, never break: a ladder-shaped action emits dozens of logs and a single repay can carry
        // several credits
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length < 2) continue;
            address who = address(uint160(uint256(logs[i].topics[1])));
            if (logs[i].topics[0] == IUniPoolPairCore.Supplied.selector) {
                (bool isToken0,, uint128 shares) = abi.decode(logs[i].data, (bool, uint128, uint128));
                creditedShares[who][isToken0] += shares;
                numSuppliedEvents++;
                if (_legKind == LEG_REPAY) numRehomeCredits++;
                if (shares == 0) numZeroShareCredits++;
            } else if (logs[i].topics[0] == IUniPoolPairCore.Unsupplied.selector) {
                (bool isToken0,, uint256 paid, uint128 shares,) =
                    abi.decode(logs[i].data, (bool, uint128, uint256, uint128, uint128));
                burnedShares[who][isToken0] += shares;
                paidReported[who][isToken0] += paid;
            }
        }
    }

    function _record() internal {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        if (l0.supplyIndex > maxSupplyIndex0) maxSupplyIndex0 = l0.supplyIndex;
        if (l1.supplyIndex > maxSupplyIndex1) maxSupplyIndex1 = l1.supplyIndex;
        for (uint256 i = 0; i < suppliers.length; i++) {
            for (uint256 k = 0; k < 2; k++) {
                (uint128 raw, uint128 shares,) = ip.getSupplyPosition(suppliers[i], k == 0);
                if (shares == 0) continue;
                uint256 ratio = uint256(raw) * WAD / shares;
                if (ratio > maxRawPerShareWad) maxRawPerShareWad = ratio;
            }
        }
    }

    function setStabilizeFirst(bool on) external {
        stabilizeFirst = on;
    }

    function supplierCount() external view returns (uint256 count_) {
        count_ = suppliers.length;
    }

    function supplierAt(uint256 i) external view returns (address who_) {
        who_ = suppliers[i];
    }

    /// @notice The operands of the last COMPLETED differential probe (live or violating) — the failure message's
    /// payload.
    function lastProbe() external view returns (ProbeFrame memory probe_) {
        probe_ = _probe;
    }

    /* ─────────────────────────── supply actions
    ─────────────────────────── */

    /// @notice Deposit as one of the personas. Bounded well above the share quantum so the run is not eaten by
    /// `require(shares_ > 0)`; `h_lendDust` probes the other side of that guard.
    function h_lend(uint256 actorSeed, bool isToken0, uint256 amtSeed) external act {
        _legKind = LEG_LEND;
        _lendAs(_actor(actorSeed), isToken0, uint128(bound(amtSeed, 1e12, 400e18)));
    }

    /// @notice Deposit an amount that may buy NO share at the seeded index — the {UniPoolPairSupply} :51 guard. A
    /// refusal must credit nothing at all, which is what the credit-mismatch latch checks on the success side and
    /// the closed share ledger checks on the failure side.
    function h_lendDust(uint256 actorSeed, bool isToken0, uint256 amtSeed) external act {
        _legKind = LEG_LEND;
        _lendAs(_actor(actorSeed), isToken0, uint128(bound(amtSeed, 1, 1e6)));
    }

    /// @notice Redeem a FRACTION of the live SHARE claim. Slice-sized on purpose: an absolute seed trips
    /// `shares <= pos.shares` almost always, and then a position is never walked down over many calls.
    function h_unlendSlice(uint256 actorSeed, bool isToken0, uint256 bpsSeed) external act {
        _legKind = LEG_UNLEND;
        address who = _actor(actorSeed);
        (, uint128 held,) = ip.getSupplyPosition(who, isToken0);
        if (held == 0) return;
        uint128 sharesOut = uint128(uint256(held) * bound(bpsSeed, 1, 9999) / 10_000);
        _exit(who, isToken0, sharesOut == 0 ? 1 : sharesOut);
    }

    /// @notice `unlendShares(pos.shares)` — the `sharesOut == pos.shares` branch of
    /// {UniPoolPairSupply._principalFollowing}, the ONLY path that releases `pos.raw` with no `fullMulDivUp` ceil.
    /// A distinct code path, so a distinct action.
    function h_unlendAll(uint256 actorSeed, bool isToken0) external act {
        _legKind = LEG_UNLEND;
        address who = _actor(actorSeed);
        (, uint128 held,) = ip.getSupplyPosition(who, isToken0);
        if (held == 0) return;
        _exit(who, isToken0, held);
    }

    /// @notice Redeem exactly ONE SHARE on a seasoned position — the minimal exit the share door admits. Highest-
    /// signal action in the suite: `amount_ = ceil(1·raw/shares)` charges that whole share's principal, so on a
    /// coarse position a single share is a large principal debit. The action most likely to expose an over-debit
    /// or an aggregate clamp.
    function h_unlendOneShare(uint256 actorSeed, bool isToken0) external act {
        _legKind = LEG_UNLEND;
        address who = _actor(actorSeed);
        (, uint128 held,) = ip.getSupplyPosition(who, isToken0);
        if (held == 0) return;
        numOneShareExit++;
        _exit(who, isToken0, 1);
    }

    /// @notice Size the exit off {IUniPoolPairViews.getLentExitCapacity} so the capacity gate admits it BY
    /// CONSTRUCTION, instead of counting reverts.
    /// @dev That view is deliberately WORST-CASE — it charges the whole `(L − RAY)/RAY` band as fronted yield —
    /// so
    /// at the seeded index it under-sizes hard and this action is often a no-op. That is the point of having it
    /// alongside the raw-sized exits rather than instead of them: this one proves an admissible exit is always
    /// honoured, the others keep the gate under pressure.
    function h_unlendWithinCapacity(uint256 actorSeed, bool isToken0, uint256 bpsSeed) external act {
        _legKind = LEG_UNLEND;
        address who = _actor(actorSeed);
        (, uint128 held,) = ip.getSupplyPosition(who, isToken0);
        if (held == 0) return;
        uint256 capacity = ip.getLentExitCapacity(isToken0);
        if (capacity == 0) return;
        // the sizer speaks in underlying; floor it back into shares through the production conversion so the
        // payout it bounds is the one the exit will actually make
        uint256 capShares = SupplyIndex._toShares(capacity, _supplyIndexOf(isToken0));
        uint128 ceiling = capShares < held ? uint128(capShares) : held;
        uint128 sharesOut = uint128(uint256(ceiling) * bound(bpsSeed, 1, 10_000) / 10_000);
        _exit(who, isToken0, sharesOut == 0 ? 1 : sharesOut);
    }

    /// @notice THE differential probe: `unlendAssets(a)` then `unlendAssets(b)` against `unlendAssets(a + b)` from
    /// the SAME starting state, at the SAME index, inside ONE call.
    ///
    /// @dev POINTED AT THE ASSETS DOOR, which is the only exit that still ceils the burn: `sharesOut =
    /// ceil(assets·RAY/L)`, so two slices ceil TWICE and destroy shares the single call keeps. That is the exact
    /// rounding the campaign was built to hunt, and
    /// {UniPoolPairSupplyShareAccountingInvariantTest.test_unlendAssets_slicingBurnsMoreSharesForTheSameCash} is
    /// its directed one-shot. The share door cannot host it: `unlendShares` burns exactly the count the caller
    /// names, so both paths burn `a + b` shares, both end on the same residual, and every clause below collapses
    /// to an arithmetic theorem with no reachable strict gap —
    /// {UniPoolPairSupplyShareAccountingInvariantTest.test_unlendShares_slicingForfeitsTheSubShareRemainder} pins
    /// the one wedge that door does carry.
    ///
    /// What is asserted is path dominance in every currency:
    ///   1. shares burned — `ceil(a·RAY/L) + ceil(b·RAY/L) >= ceil((a + b)·RAY/L)`, STRICT whenever both slices
    ///      carry a sub-share remainder. This is the gap `numStrictSharesGap` counts.
    ///   2. principal released — `d1 + d2 >= dOne`: `d1 >= sA·r/s` and `d2 >= sB·(r − d1)/(s − sA)`, whose sum
    /// is
    ///      non-decreasing in `d1` (the coefficient is `1 − sB/(s − sA) >= 0`) and equals `(sA + sB)·r/s` at the
    ///      floor, which is `>= sOne·r/s`; the sum is an integer, so it clears `ceil(sOne·r/s)`.
    ///   3. cash paid — CONSERVATION, not a differential: the assets door pays the amount the caller NAMED, so
    ///      both paths move exactly `a + b` and the WALLET is the witness. It has no gap to measure and is
    ///      deliberately kept out of the strict-gap telemetry.
    ///   4. held value (cash taken + value still owned) — the sliced path's extra burn is value it forfeits for
    ///      the very same cash. NO tolerance.
    ///   5. neither path may out-draw the position's own production valuation. No tolerance at all.
    ///
    /// MECHANICS. `vm.snapshotState` swaps the state DB but does NOT unwind the executing call frame, so path A's
    /// measurements survive in LOCALS while every storage write — the pair's, the tokens', and this handler's own
    /// ghosts — is rolled back. Hence: measure into `ProbeFrame` MEMORY, revert, then write ghosts, with nothing
    /// revert-capable after. `revertToStateAndDelete` (not `revertToState`) because {Vm} states plainly that a plain
    /// revert RETAINS the snapshot, and one retained snapshot per probe over runs × depth would accumulate.
    /// The log buffer is drained and re-armed immediately after the revert: it is a cheatcode buffer, not EVM state,
    /// so the discarded path's `Unsupplied` would otherwise be booked against a withdrawal that never happened.
    ///
    /// The index is FROZEN by committing pending accrual first: after an explicit `updateState()` in the same block
    /// `elapsed == 0`, and {UniPoolPairState._calcInterestMultiplier} then returns the stored multiplier verbatim
    /// (`deltaM == 0` ⇒ the write is `L = L`) or `RAY` (⇒ `mNew < mOld` ⇒
    /// {UniPoolPairSupplyIndex._accrueSupplyIndex}
    /// takes the RESET branch and returns BEFORE `token.supplyIndex = newL`). It is the reset BRANCH that carries
    /// the second case, not `updateState`'s `elapsed == 0` fast path — the fast path is skipped exactly when a reset
    /// is pending. The theorem is still CHECKED: a moved index marks the probe VOID rather than failing it.
    function h_unlendAssetsSlicedVsSingle(uint256 actorSeed, bool isToken0, uint256 aSeed, uint256 bSeed) external act {
        _legKind = LEG_PROBE;
        try pair.updateState() { }
        catch {
            numProbeSkipped++;
            return;
        }

        ProbeFrame memory f;
        f.who = _actor(actorSeed);
        f.isToken0 = isToken0;
        (f.rawStart,,) = ip.getSupplyPosition(f.who, isToken0);
        if (f.rawStart < 4) _seedProbePosition(f.who, isToken0, uint256(keccak256(abi.encode(aSeed, bSeed))));
        (f.rawStart, f.sharesStart, f.valueStart) = ip.getSupplyPosition(f.who, isToken0);
        // the door is keyed in UNDERLYING, so the admission window is too: `a` needs three wei of headroom for the
        // second slice, and one wei is already a whole share's worth of request at any index
        if (f.rawStart < 4 || f.sharesStart == 0) {
            numProbeSkipped++;
            return;
        }
        f.index = _supplyIndexOf(isToken0);
        // HASHED, not raw: the fuzz dictionary is saturated with round e18-scale values, and every one of them is
        // an exact multiple of the share price at a seeded index — precisely the case where the door's ceil is a
        // no-op and both paths coincide. Drawing the slice off the raw seed makes the exact-multiple regime the
        // campaign's default and the remainder regime a coincidence, which is how a green run ends up measuring
        // nothing. The 1-wei end of the range is pinned deterministically by
        // {UniPoolPairSupplyShareAccountingInvariantTest.test_unlendAssets_slicingBurnsMoreSharesForTheSameCash}.
        f.a = uint128(bound(aSeed, 1, uint256(f.rawStart) - 3));

        uint256 snap = vm.snapshotState();
        bool measured = _runSlicedLeg(f, bSeed);
        if (!vm.revertToStateAndDelete(snap)) {
            // the discarded path was NOT discarded: the ghosts and the chain now disagree by construction
            sawProbeSnapshotLost = true;
            _legOk = false;
            return;
        }
        vm.getRecordedLogs();
        vm.recordLogs();
        if (!measured) {
            numProbeVoid++;
            return;
        }
        _runSingleLegAndJudge(f);
    }

    /* ─────────────────────────── background actions
    ─────────────────────────── */

    /// @notice Borrow as a persona, with the persona as the loan OWNER — the re-home path credits `loan.owner`, so
    /// a handler-owned loan could never reach a tracked supply position.
    function h_borrow(uint256 actorSeed, uint256 amtSeed, uint256 marginSeed, bool isToken0, bool collateralLent)
        external
        act
    {
        _tryBorrowOne(
            _actor(actorSeed),
            isToken0,
            uint128(bound(amtSeed, 1e15, 200e18)),
            int16(int256(bound(marginSeed, 1, 40))),
            collateralLent
        );
    }

    /// @notice Ladder a side's gross debt up to the `sideCap` gate — the setup for a lent-collateral repay landing
    /// PAST the cap, where {UniPoolPairClaim.lentExitPaysCash} sends the WHOLE stack home. Without it the second
    /// writer of a supply position is dead code in the campaign and `raw >= shares` is only ever tested against the
    /// writer that provably preserves it.
    function h_borrowLadder(uint256 actorSeed, uint256 targetSeed, bool isToken0, bool collateralLent) external act {
        address who = _actor(actorSeed);
        uint256 cap = pair.committedSideCap(isToken0);
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 target = bound(targetSeed, l.totalBorrowed + l.frontedYield, cap + 30e18);
        for (uint256 k = 0; k < 70; k++) {
            Ledger memory lc = isToken0 ? pair.ledger0() : pair.ledger1();
            uint256 cur = lc.totalBorrowed + lc.frontedYield;
            if (cur >= target) break;
            uint256 remaining = target - cur;
            _tryBorrowOne(
                who, isToken0, uint128(remaining < 25e18 ? remaining : 25e18), int16(int256(6 + k)), collateralLent
            );
        }
    }

    /// @notice Repay a persona-owned loan, PARTIALLY or in full. Both matter: the partial branch is the one where
    /// {UniPoolPairRepay} :203-206 clamps the raw leg down to the share payout (and can legitimately credit a
    /// `(0, 0)` slice — counted separately, because seeing zero of those means the clamp was never exercised); the
    /// total branch credits `loan.collateral` unclamped alongside `loan.collateralShares`.
    function h_repay(uint256 idxSeed, uint256 fracSeed) external act {
        _legKind = LEG_REPAY;
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        LoanInfo memory loan = ip.getLoan(loans[i]);
        if (loan.owner == address(0) || loan.amount == 0) return;
        RepayParams memory rp = RepayParams({
            loanId: loans[i],
            amount: uint128(bound(fracSeed, 1, loan.amount)),
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        vm.prank(loan.owner);
        try pair.repay(rp, LoanBook.batchOf(address(pair), rp.loanId)) returns (bool, uint256, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            numRepay++;
        } catch {
            _legOk = false;
        }
    }

    function h_lendCollateral(uint256 idxSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        LoanInfo memory loan = ip.getLoan(loans[i]);
        if (loan.owner == address(0)) return;
        vm.prank(loan.owner);
        try pair.lendCollateral(loans[i], LoanBook.batchOf(address(pair), loans[i])) returns (bytes memory lbBatch2) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            numCollatToggle++;
        } catch { }
    }

    function h_unlendCollateral(uint256 idxSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        LoanInfo memory loan = ip.getLoan(loans[i]);
        if (loan.owner == address(0)) return;
        vm.prank(loan.owner);
        try pair.unlendCollateral(loans[i], LoanBook.batchOf(address(pair), loans[i])) returns (bytes memory lbBatch3) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch3);
            numCollatToggle++;
        } catch { }
    }

    /// @notice Move `pricingReserve` — hence the shared lend budget and `sideCap` — without touching `L` or any
    /// position. The cheapest way to vary the exit regime, and the only voluntary path that can SHRINK the cap
    /// with no time passing.
    function h_swap(bool isToken0Out, uint256 amtSeed) external act {
        (uint256 r0, uint256 r1) = ip.getReserves();
        uint256 reserveIn = isToken0Out ? r1 : r0;
        if (reserveIn < 3e9) return;
        uint128 amountIn = uint128(bound(amtSeed, 1e9, reserveIn / 3));
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        tokenIn.mint(address(this), amountIn);
        try pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        ) {
            numSwap++;
        } catch { }
    }

    /// @notice Build `orderBalance` / `fillClaimsOwed` set-aside floors, which shrink
    /// {UniPoolPairClaim._escrowExitPayoutBase} and make `_admitFrontOrRevert` bind on the exit legs.
    function h_placeOrder(bool inputIsToken0, uint256 tickSeed, uint256 amtSeed, bool wantsLent) external act {
        int24 tick = _spotTick() + int16(int256(bound(tickSeed, 0, 20))) - 10;
        try pair.placeOrder(inputIsToken0, tick, uint128(bound(amtSeed, 1e15, 200e18)), wantsLent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderIds.push(id);
            numPlace++;
        } catch { }
    }

    function h_cancelOrder(uint256 idxSeed) external act {
        if (orderIds.length == 0) return;
        uint256 id = orderIds[bound(idxSeed, 0, orderIds.length - 1)];
        try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            numCancel++;
        } catch { }
    }

    /// @notice Drain the physical partition so an exit has to FRONT instead of being paid from present tokens.
    function h_fillTick(uint256 tickSeed, uint256 amtSeed, bool isToken0Out) external act {
        int24 tick = _spotTick() + int16(int256(bound(tickSeed, 0, 20))) - 10;
        try pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out,
                tick: tick,
                amountIn: uint128(bound(amtSeed, 1e15, 100e18)),
                amountOut: 0,
                to: address(this)
            })
        ) {
            numFill++;
        } catch { }
    }

    /// @notice THE ONLY THING THAT MOVES `L`. {UniPoolPairSupplyIndex._accrueSupplyIndex} returns early unless a
    /// multiplier delta landed under live debt, and that delta is purely time-driven — so without warps (and
    /// without the borrows that make `scaledBorrow > 0`) every position sits at `value == raw` forever and the
    /// yield leg of the whole suite is vacuous. A warp writes no storage on its own: the accrual is committed by
    /// the next entry point, every one of which opens with `State.updateState()`.
    function h_warp(uint256 dtSeed) external act {
        vm.warp(vm.getBlockTimestamp() + bound(dtSeed, 1 hours, 60 days));
    }

    /// @notice A bare accrual commit with no voluntary leg. Runs UNWRAPPED on purpose — "the preamble never bricks"
    /// is itself an invariant (the arithmetic-panic failure class).
    function h_accrue() external act {
        pair.updateState();
    }

    /* ─────────────────────────── internals
    ─────────────────────────── */

    function _actor(uint256 seed) internal view returns (address who_) {
        who_ = suppliers[bound(seed, 0, suppliers.length - 1)];
    }

    function _supplyIndexOf(bool isToken0) internal view returns (uint256 index_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        index_ = l.supplyIndex;
    }

    function _lendAs(address who, bool isToken0, uint128 offered) internal {
        (uint128 rawBefore, uint128 sharesBefore,) = ip.getSupplyPosition(who, isToken0);
        vm.prank(who);
        try pair.lendAssets(isToken0, offered, address(0)) returns (uint128 minted, uint128 pulled) {
            numLendOk++;
            // SHARE-EXACT ADMISSION: the pull is the shares' image rounded DOWN, so it can never exceed the offer —
            // the sub-quantum remainder stays in the lender's wallet
            if (pulled > offered) sawLendPulledMoreThanOffered = true;
            (uint128 rawAfter, uint128 sharesAfter,) = ip.getSupplyPosition(who, isToken0);
            if (rawAfter - rawBefore != pulled || sharesAfter - sharesBefore != minted) sawLendCreditMismatch = true;
        } catch {
            numLendGated++;
            _legOk = false;
        }
    }

    function _exit(address who, bool isToken0, uint128 sharesOut) internal {
        MockERC20 tok = isToken0 ? token0 : token1;
        ExitFrame memory f;
        f.who = who;
        f.isToken0 = isToken0;
        f.requested = sharesOut;
        (f.rawBefore, f.sharesBefore,) = ip.getSupplyPosition(who, isToken0);
        f.balBefore = tok.balanceOf(who);
        vm.prank(who);
        try pair.unlendShares(isToken0, sharesOut, address(0)) returns (uint256 withdrawn, uint128 debited) {
            numUnlendOk++;
            f.withdrawn = withdrawn;
            f.debited = debited;
            _bookExit(f);
        } catch {
            // BLOCK-AND-RETRY: {UniPoolPairSupply._settleExit} debits FIRST and gates after, so a refused exit must
            // be atomic. That is checked here instead of shrugging the branch away.
            numLentExitGated++;
            _legOk = false;
            if (tok.balanceOf(who) != f.balBefore) sawGatedExitMovedMoney = true;
        }
    }

    /// @notice The per-call money oracle. Every clause is anchored on something the pair did NOT hand us: the
    /// supplier's ERC-20 balance, and the position's own storage.
    /// @param f The exit's before/after frame.
    function _bookExit(ExitFrame memory f) internal {
        MockERC20 tok = f.isToken0 ? token0 : token1;
        uint256 balAfter = tok.balanceOf(f.who);
        if (balAfter < f.balBefore) {
            sawPayoutMissedTheSupplier = true;
            return;
        }
        uint256 got = balAfter - f.balBefore;
        (uint128 rawAfter, uint128 sharesAfter,) = ip.getSupplyPosition(f.who, f.isToken0);
        uint128 burned = f.sharesBefore - sharesAfter;

        // the reported payout is `owed`, the very argument handed to `safeTransfer`; reading it back proves nothing.
        // The BALANCE is the independent witness — it is what catches a wrong recipient or a wrong amount
        if (got != f.withdrawn) sawPayoutMissedTheSupplier = true;
        // and the cash must be exactly the BURNED SHARES' value at the live index: the production formula, called
        // (it is `internal pure`), never re-implemented — a test-side `shares * L / RAY` drifts silently and passes
        if (f.withdrawn != SupplyIndex._toUnderlying(burned, _supplyIndexOf(f.isToken0))) {
            sawPayoutNotShareValued = true;
        }
        if (f.debited != f.rawBefore - rawAfter) sawPrincipalDebitMismatch = true;
        if (burned != f.requested) sawBurnNotExactlyRequested = true;
        // the debit FOLLOWS the burned shares, rounded UP: cross-multiplied so no production formula is re-derived
        if (uint256(f.debited) * f.sharesBefore < uint256(burned) * f.rawBefore) {
            sawPrincipalDebitBelowShareBacking = true;
        }

        paidOut[f.who][f.isToken0] += got;
    }

    /// @notice The probe's own admission: a fuzz-chosen persona is usually EMPTY, and an empty position can only
    /// ever be SKIPPED. The seed runs through production `lendAssets`, and its `Supplied` is drained into the
    /// ghosts HERE — the log buffer is discarded wholesale after the snapshot revert, so a credit left sitting in
    /// it would vanish from the closed per-supplier ledger.
    /// @dev Bounded FOUR ORDERS below {h_lend}'s deposit, and that ceiling is load-bearing rather than timid:
    /// `supplyBalance` is a `sideCap` weight, and {h_borrowLadder} borrows up to `cap + 30e18` in 25e18 rungs — so
    /// a probe that seeded at `h_lend` scale would raise the cap on every empty persona it met and the ladder
    /// would answer with dozens more loans per call. The probe needs a position, not a large one: at any seeded
    /// index 1e12 wei is billions of shares.
    /// @param who The persona to seed.
    /// @param isToken0 Whether the seeded side is token0.
    /// @param amtSeed The seed for the deposit size.
    function _seedProbePosition(address who, bool isToken0, uint256 amtSeed) internal {
        vm.prank(who);
        try pair.lendAssets(isToken0, uint128(bound(amtSeed, 1e12, 1e15)), address(0)) returns (uint128, uint128) {
            numProbeSeeded++;
            _drainSupplyLogs(vm.getRecordedLogs());
        } catch {
            vm.getRecordedLogs();
        }
        vm.recordLogs();
    }

    /// @notice Runs `unlendAssets(a)` then `unlendAssets(b)` and measures both into `f` (MEMORY — it must survive
    /// the revert).
    /// @param f The probe frame, mutated in place.
    /// @param bSeed The seed for the second slice, bound off the MID-position's valuation.
    /// @return measured_ Whether both slices landed at an unmoved index and the split stayed off the full-exit branch.
    function _runSlicedLeg(ProbeFrame memory f, uint256 bSeed) internal returns (bool measured_) {
        uint256 balBefore = (f.isToken0 ? token0 : token1).balanceOf(f.who);
        vm.prank(f.who);
        try pair.unlendAssets(f.isToken0, f.a, address(0)) returns (uint128, uint128 debit1) {
            f.rawSliced = debit1;
            if (!_boundSecondSlice(f, bSeed)) return false;
            vm.prank(f.who);
            try pair.unlendAssets(f.isToken0, f.b, address(0)) returns (uint128, uint128 debit2) {
                (, uint128 sharesEnd, uint256 valueEnd) = ip.getSupplyPosition(f.who, f.isToken0);
                f.rawSliced += debit2;
                f.cashSliced = (f.isToken0 ? token0 : token1).balanceOf(f.who) - balBefore;
                f.sharesSliced = uint256(f.sharesStart) - sharesEnd;
                f.leftSliced = valueEnd;
                measured_ = _supplyIndexOf(f.isToken0) == f.index;
            } catch { }
        } catch { }
    }

    /// @notice Sizes the second slice off the MID position and rejects the splits that would stop the comparison
    /// being about slicing. Its own frame purely to keep {_runSlicedLeg} off the stack limit.
    /// @param f The probe frame, mutated in place.
    /// @param bSeed The seed for the second slice.
    /// @return ok_ Whether the split is admissible.
    function _boundSecondSlice(ProbeFrame memory f, uint256 bSeed) internal returns (bool ok_) {
        (, uint128 sharesMid, uint256 valueMid) = ip.getSupplyPosition(f.who, f.isToken0);
        if (sharesMid == 0 || valueMid == 0) return false;
        // bound `b` off the MID position's VALUATION, which keeps the second slice's ceil'd burn inside the shares
        // still held; the uint128 room clamp keeps `a + b` inside the door's own argument width
        uint256 room = uint256(type(uint128).max) - f.a;
        // hashed for the same reason `a` is
        f.b = uint128(bound(bSeed, 1, valueMid < room ? valueMid : room));
        // reject the split that would send the SINGLE call down the `sharesOut == pos.shares` shortcut of
        // {UniPoolPairSupply._principalFollowing}: both paths must stay on the general ceil
        ok_ = SupplyIndex._sharesToBurnFor(uint256(f.a) + f.b, f.index) != f.sharesStart;
    }

    function _runSingleLegAndJudge(ProbeFrame memory f) internal {
        MockERC20 tok = f.isToken0 ? token0 : token1;
        uint256 balBefore = tok.balanceOf(f.who);
        vm.prank(f.who);
        try pair.unlendAssets(f.isToken0, uint128(uint256(f.a) + f.b), address(0)) returns (uint128, uint128 rawOne) {
            // book the money BEFORE the void gate: this leg COMMITTED, so its `Unsupplied` reaches `paidReported`
            // through `_post` whatever the probe decides, and a void return that skipped the wallet side would
            // open the per-supplier cash ledger by exactly this payout
            f.cashOne = tok.balanceOf(f.who) - balBefore;
            paidOut[f.who][f.isToken0] += f.cashOne;
            if (_supplyIndexOf(f.isToken0) != f.index) {
                numProbeVoid++;
                return;
            }
            (, uint128 sharesEnd, uint256 valueEnd) = ip.getSupplyPosition(f.who, f.isToken0);
            f.rawOne = rawOne;
            f.sharesOne = uint256(f.sharesStart) - sharesEnd;
            f.leftOne = valueEnd;
            numProbeLive++;
            _judgeProbe(f);
        } catch {
            // the two slices cleared a gate the single call could not: `_admitFrontOrRevert` books the whole advance
            // at once and `_requireLentExitCapacity` reads post-debit, so a larger single exit can breach a ceiling
            // two smaller ones clear. That is a gate ORDERING difference, not value extraction — every slice is
            // still individually bounded by its own burned shares — so the probe is VOID, not failed.
            numProbeSingleGated++;
            numProbeVoid++;
            _legOk = false;
        }
    }

    function _judgeProbe(ProbeFrame memory f) internal {
        uint256 named = uint256(f.a) + f.b;
        uint256 heldSliced = f.cashSliced + f.leftSliced;
        uint256 heldOne = f.cashOne + f.leftOne;

        if (f.sharesSliced < f.sharesOne) {
            sawSlicingBurnsFewerShares = true;
            _probe = f;
        }
        if (f.rawSliced < f.rawOne) {
            sawSlicingReleasesLessPrincipal = true;
            _probe = f;
        }
        // CONSERVATION, not a differential, and the reason it is stated as an equality against the NAMED amount
        // rather than as a comparison between the paths: the assets door pays exactly what the caller asked for,
        // so the two paths can never separate here and a `cashSliced > cashOne` clause would be decoration. The
        // WALLET is the witness — the return value is `shares_`, not the cash. Excluded from the strict-gap
        // telemetry below, which counts only the two clauses that CAN separate.
        if (f.cashSliced != named || f.cashOne != named) {
            sawProbePaidOtherThanNamed = true;
            _probe = f;
        }
        // NO tolerance: both paths took the same cash, so this is the extra burn's forfeited value alone
        if (heldSliced > heldOne) {
            sawSlicingHeldValueGain = true;
            _probe = f;
        }
        if (heldSliced > f.valueStart || heldOne > f.valueStart) {
            sawPathOutdrawsEntitlement = true;
            _probe = f;
        }

        // non-vacuity telemetry: a walk where these stay zero only ever saw degenerate equalities and proved
        // nothing about the ceil the door carries. On a FUZZED probe the gap is a coin flip per live probe — it
        // needs the two slices' sub-share remainders to SUM below one whole share — so the floor asserted on these
        // is driven from
        // {UniPoolPairSupplyShareAccountingInvariantTest.test_theSlicingProbeSeparatesTheTwoPathsOnADeterministicWalk},
        // whose one-wei slices put both remainders there by construction rather than by luck
        if (f.sharesSliced > f.sharesOne) numStrictSharesGap++;
        if (f.rawSliced > f.rawOne) numStrictRawGap++;
        if (heldSliced < heldOne) numStrictHeldGap++;
        if (!sawSlicingBurnsFewerShares && !sawSlicingHeldValueGain) _probe = f;
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, grid);
    }

    function _validTick(bool isToken0, int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = ip.getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 m = isToken0 ? ip.getInterestMultiplier0() : ip.getInterestMultiplier1();
        tick_ = ip.calcTickAtPrice(price, m, ip.previewYieldAccumulator(isToken0), true) + ip.getTickBuffer() + margin;
    }

    function _tryBorrowOne(address who, bool isToken0, uint128 amount, int16 margin, bool collateralLent) internal {
        if (amount == 0) return;
        int24 tick = _validTick(isToken0, margin);
        // a finer grid or a flatter curve holds less on a tick than the default pair: the loan takes what its tick
        // holds
        uint256 room = borrowRoom(ip, tick, isToken0);
        if (amount > room) amount = uint128(room);
        if (amount == 0) return;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
        vm.prank(who);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory lbBatch4) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
            loans.push(id);
            numBorrow++;
            // the lend opt-in is a SECOND, owner-only call now, so `collateralLent` means "borrow, then opt in".
            // Its own try/catch: the budget is all-or-nothing and can already be full, and a refusal must leave a
            // live NON-LENT loan rather than dropping the rung. Landing it HERE (rather than leaving it to
            // `h_lendCollateral` to find the loan later) is what keeps {h_borrowLadder}'s stated purpose alive —
            // a ladder of LENT-collateral loans against the cap is the only setup that reaches
            // {UniPoolPairRepay._rehomeCollateral}, the second writer of a supply position.
            if (collateralLent) {
                vm.prank(who);
                try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory lbBatch5) {
                    LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
                    numLendCollatOnBorrow++;
                } catch { }
            }
        } catch { }
    }
}

/// @title Stateful invariant suite: a supplier can never extract more than the shares he holds entitle him to, and
/// slicing an exit never dominates taking it in one call.
/// @notice The pair's standalone supply ledger has EXACTLY TWO writers of `pos.shares` in all of `src/` —
/// {UniPoolPairSupply._creditSupplyPosition} (`+=`) and {UniPoolPairSupply._settleExit} (`-= sharesOut`) — both
/// checked arithmetic, both mirrored by an event carrying the exact share delta. Liquidation NEVER
/// touches a supply position: it re-homes seized lent-collateral shares to `reserveShares`, an asymmetry worth
/// naming, since a repay past the capacity cap re-homes to the OWNER while a liquidation re-homes to the RESERVE.
/// That grep result is what licenses the EXACT equality below rather than an inequality, and it is what makes
/// per-account attribution safe against the liquidation every entry preamble can commit.
///
/// FOUR PROPERTIES, and what each adds over the art that already exists:
///
///  * `invariant_supplyPositionPrincipalNeverFallsBelowItsShares` — `raw >= shares`, plus no share-less principal.
///    This is the precondition without which the position's principal keeps meaning what the ledger says it means:
///    `raw < shares` makes `_principalFollowing`'s `ceil(sharesOut·raw/shares)` release LESS raw per share than a
///    share is worth, so the budget occupancy and the side capacity a position holds stop tracking its claim. The
///    share door no longer STRANDS on it — `unlendShares` gates on `pos.shares`, so a `(raw = 0, shares = 1)`
///    position still redeems its share — but the accounting deformation is the same and the invariant still has
///    teeth. `lendAssets`/`lendShares` cannot enter that lattice (`L >= RAY` ⇒ `shares <= assets`) and the exits
///    provably preserve it, which leaves {UniPoolPairRepay}'s re-home — two INDEPENDENT floors
///    over the same repaid fraction plus a downward payout clamp ({UniPoolPairRepay} :203-206) — as the sole writer
///    that could break it. It is safe today; this is what keeps it safe tomorrow, which is why the handler drives
///    the re-home deliberately and `afterInvariant` prints how often it fired.
///
///  * `invariant_supplyPositionsNeverExceedTheSideAggregates` — `Σ pos.raw <= supplyBalance` and
///    `Σ pos.shares <= totalSupplyShares`. Both exit debits use `zeroFloorSub` ({UniPoolPairSupply._settleExit}),
///    which SILENTLY CLAMPS: a per-position over-debit would be masked at the aggregate rather than reverting, and
///    nothing in the repo checks the two ledgers against each other.
///
///  * `invariant_supplyShareLedgerIsClosedPerSupplier` — `burned + held == credited` per (supplier, side), read
///    from the EVENT stream against the STORAGE, so the two must agree; plus the money oracles latched per call.
///    Deliberately NOT accompanied by the cumulative value inequality `Σpaid + value(held) <= value(credited)`: that
///    statement follows in three lines from ledger closure, from `owed = _toUnderlying(sharesOut, L)`, and from
///    `L` monotone-up (already asserted per-action by {UniPoolPairStatefulInvariantsTest}'s `_snap`), so it adds no
///    detection power — and it is monotone-LOOSENING in accrual, meaning a bug that over-credits shares inflates
///    its right-hand side and makes it MORE likely to pass. The exact equality is the version with teeth.
///
///  * `invariant_slicingNeverDominatesTheSingleCall` — the atomic two-path differential, run against the ASSETS
///    door, the only exit whose burn still ceils; see {SupplyShareHandler.h_unlendAssetsSlicedVsSingle} for the
///    full statement and for why the share door cannot carry it.
///
/// FIXTURE. `setUp` seeds both supply indices to `50·RAY` through the harness's existing `forceSupplyIndex` seam.
/// This is not decoration: the ENTIRE slicing phenomenon has a hard on/off switch at `L > RAY`. `lend` books
/// `raw = floor(shares·L/RAY)`, so `raw/shares ≈ L/RAY`, and the exits only ever DECREASE that ratio — at
/// `raw == shares` every ceil is exact and every clause of every property collapses to an equality. Waiting for
/// accrual to lift `L` is not a plan: it is what makes a run green and empty. What the seam COSTS is real and is
/// paid on the SHARE door: `unlendShares` pays `shares·L/RAY` against a `supplyBalance` that was booked before the
/// index was moved, so its payout is ~50× the principal it debits with no cash behind it, and the availability
/// gates ({UniPoolPairClaim._admitFrontOrRevert}, `_requireLentExitCapacity`) refuse most such exits — which is
/// exactly what a probe on that door would end up measuring. The ASSETS door does not pay that tax: it pays the
/// NAMED amount, sized off `pos.raw`, so the probe measures rounding rather than the gate.
/// {test_theSlicingProbeSeparatesTheTwoPathsOnADeterministicWalk} ASSERTS the strict-gap counters off a walk it
/// drives itself — a zero there is a FAILED RUN SETUP, not a pass, and it fails as one — which carries the
/// `L > RAY` half of the criterion too: a strict shares gap is unreachable while the share quantum is one wei, so
/// it cannot be reached at all in a fixture that never left the identity regime. It is a DIRECTED test and not an
/// `afterInvariant` guard because a random campaign cannot be made to guarantee the regime, and a floor that
/// depends on the draw is a red on a healthy tree; see the note at the foot of `afterInvariant` for the
/// process-global accumulator this replaced and why it could not be scoped. `maxRawPerShareWad` stays REPORTED
/// beside it. The seam writes only
/// the index and leaves `reserveShares` un-repriced (unlike {PartialUnlendHarness.seedToken0Index}, which cannot
/// be reused because it lives on a different harness): no assertion in this suite reads `reserveShares`, and none
/// of the exit gates do either — {UniPoolPairClaim._escrowExitPayoutBase} and `getSideCap` both price off
/// `pricingReserve`.
contract UniPoolPairSupplyShareAccountingInvariantTest is BackingSurplusOracle {
    uint256 internal constant SEED_SUPPLY_INDEX = 50 * RAY;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal ip;
    SupplyShareHandler internal handler;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = OnePercentGrid.TIER;
    }

    function setUp() public virtual {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), _tier(), 1000e18, 500e18, lp, _pairConfig()
        );
        pair = UniPoolPairFillHarness(address(p));
        ip = IUniPoolPair(address(pair));

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);

        // the share quantum is the whole experiment: at `L == RAY` it is one wei and every property is an identity
        pair.forceSupplyIndex(true, SEED_SUPPLY_INDEX);
        pair.forceSupplyIndex(false, SEED_SUPPLY_INDEX);

        handler = new SupplyShareHandler(pair, token0, token1);
        // settle pending liquidations BEFORE each leg, so a probe is never measured across one its own preamble ran
        handler.setStabilizeFirst(true);

        bytes4[] memory sel = new bytes4[](31);
        sel[0] = SupplyShareHandler.h_lend.selector;
        sel[1] = SupplyShareHandler.h_lend.selector;
        sel[2] = SupplyShareHandler.h_lend.selector;
        sel[3] = SupplyShareHandler.h_lendDust.selector;
        sel[4] = SupplyShareHandler.h_unlendSlice.selector;
        sel[5] = SupplyShareHandler.h_unlendSlice.selector;
        sel[6] = SupplyShareHandler.h_unlendSlice.selector;
        sel[7] = SupplyShareHandler.h_unlendAll.selector;
        sel[8] = SupplyShareHandler.h_unlendOneShare.selector;
        sel[9] = SupplyShareHandler.h_unlendOneShare.selector;
        sel[10] = SupplyShareHandler.h_unlendWithinCapacity.selector;
        sel[11] = SupplyShareHandler.h_unlendAssetsSlicedVsSingle.selector;
        sel[12] = SupplyShareHandler.h_unlendAssetsSlicedVsSingle.selector;
        sel[13] = SupplyShareHandler.h_unlendAssetsSlicedVsSingle.selector;
        sel[14] = SupplyShareHandler.h_unlendAssetsSlicedVsSingle.selector;
        sel[15] = SupplyShareHandler.h_unlendAssetsSlicedVsSingle.selector;
        sel[16] = SupplyShareHandler.h_borrow.selector;
        sel[17] = SupplyShareHandler.h_borrow.selector;
        sel[18] = SupplyShareHandler.h_borrowLadder.selector;
        sel[19] = SupplyShareHandler.h_repay.selector;
        sel[20] = SupplyShareHandler.h_repay.selector;
        sel[21] = SupplyShareHandler.h_lendCollateral.selector;
        sel[22] = SupplyShareHandler.h_unlendCollateral.selector;
        sel[23] = SupplyShareHandler.h_swap.selector;
        sel[24] = SupplyShareHandler.h_swap.selector;
        sel[25] = SupplyShareHandler.h_placeOrder.selector;
        sel[26] = SupplyShareHandler.h_cancelOrder.selector;
        sel[27] = SupplyShareHandler.h_fillTick.selector;
        sel[28] = SupplyShareHandler.h_warp.selector;
        sel[29] = SupplyShareHandler.h_warp.selector;
        sel[30] = SupplyShareHandler.h_accrue.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sel }));
        targetContract(address(handler));
    }

    /* ─────────────────────────── invariants
    ─────────────────────────── */

    /// @notice A supply position's principal never falls below its shares, and principal never survives without
    /// shares behind it.
    /// @dev `raw >= shares` is the anti-stranding precondition (see the contract docblock for the `(2, 3)` witness).
    /// The converse clause is the one {PartialUnlendBackingTest} pins for a single call: a burn of every share
    /// debits `ceil(shares·raw/shares) == raw`, so the two fields can only reach zero TOGETHER — share-less
    /// principal would be lend-budget and side-capacity occupancy nobody could ever withdraw.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_supplyPositionPrincipalNeverFallsBelowItsShares() public view {
        uint256 n = handler.supplierCount();
        for (uint256 i = 0; i < n; i++) {
            address who = handler.supplierAt(i);
            for (uint256 k = 0; k < 2; k++) {
                (uint128 raw, uint128 shares,) = ip.getSupplyPosition(who, k == 0);
                assertGe(uint256(raw), uint256(shares), "supply: a position's principal fell below its shares");
                if (raw > 0) assertGt(uint256(shares), 0, "supply: principal survived with no shares behind it");
            }
        }
    }

    /// @notice The tracked positions never sum past the side aggregates they are slices of.
    /// @dev `<=`, not `==`: the aggregates also carry any untracked supplier. The direction is the load-bearing one
    /// — the exits debit `totalSupplyShares` and `supplyBalance` through `zeroFloorSub`, which CLAMPS instead of
    /// reverting, so an over-debit of one position would show up here as the positions outgrowing their aggregate
    /// and nowhere else. NOT `view`, and not by accident: {BackingSurplusOracle._checkIdentity} — the repo's own
    /// backing oracle, reused rather than restated — banks running extrema, and running it HERE puts it after
    /// every single call of every run instead of once on whatever state the campaign happened to stop on.
    /// {BackingSurplusOracle._check}'s `S >= 0` leak clause is deliberately NOT asserted here, and what is known
    /// about why is stated as measurement, not as mechanism. MEASURED, seed 11: `X0 = -269494955297573825225`
    /// against a POSITIVE margin — a real backing shortfall by the oracle's own definition — and the identical
    /// campaign with `SEED_SUPPLY_INDEX = RAY` and nothing else changed keeps `X >= 0` on that same seed. So the
    /// index seam is the isolated cause; WHICH path it travels is NOT established here. The leading candidate is
    /// the `reserveShares` the seam leaves un-repriced (see the FIXTURE note on this contract): that leg is inert
    /// for the exit gates the note enumerates, and the backing excess is not one of them. Asserting the leak
    /// clause over this campaign would therefore be asserting against the fixture. The directed tests below,
    /// whose deposits are all made AFTER the seam so `raw == shares·L/RAY` holds, assert the full {_check}.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_supplyPositionsNeverExceedTheSideAggregates() public {
        _checkIdentity("aggregates");
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        (uint256 raw0, uint256 shares0) = _sumPositions(true);
        (uint256 raw1, uint256 shares1) = _sumPositions(false);
        assertLe(raw0, uint256(l0.supplyBalance), "token0: the supply positions outgrew supplyBalance");
        assertLe(shares0, l0.totalSupplyShares, "token0: the supply positions outgrew totalSupplyShares");
        assertLe(raw1, uint256(l1.supplyBalance), "token1: the supply positions outgrew supplyBalance");
        assertLe(shares1, l1.totalSupplyShares, "token1: the supply positions outgrew totalSupplyShares");
    }

    /// @notice Per (supplier, side): every share ever credited to him is either still held or was burned by one of
    /// his own withdrawals, and every wei the pair said it paid him actually reached his wallet.
    /// @dev EXACT equality with ZERO tolerance, and it is exact for a structural reason, not by luck: `pos.shares`
    /// has exactly two writers, both checked arithmetic, both event-mirrored, neither saturating — unlike the
    /// AGGREGATE `totalSupplyShares`, which clamps. The two sides of the equality come from independent places (the
    /// log stream vs. the live storage), which is the only reason the statement can fail at all. Asserted
    /// per-account and never summed across suppliers, because the failure mode being hunted — one supplier
    /// over-drawing while another under-draws — nets to zero in aggregate, and the re-home MOVES shares between a
    /// loan and a position without minting, so pool-wide it is invisible by design.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_supplyShareLedgerIsClosedPerSupplier() public view {
        uint256 n = handler.supplierCount();
        for (uint256 i = 0; i < n; i++) {
            address who = handler.supplierAt(i);
            for (uint256 k = 0; k < 2; k++) {
                bool isToken0 = k == 0;
                (, uint128 held,) = ip.getSupplyPosition(who, isToken0);
                assertEq(
                    handler.burnedShares(who, isToken0) + uint256(held),
                    handler.creditedShares(who, isToken0),
                    "supply: the per-supplier share ledger is not closed"
                );
                assertEq(
                    handler.paidOut(who, isToken0),
                    handler.paidReported(who, isToken0),
                    "supply: the cash that moved differs from the cash the pair reported paying"
                );
            }
        }
        assertFalse(handler.sawPayoutMissedTheSupplier(), "unlend: the payout did not reach the withdrawing supplier");
        assertFalse(handler.sawPayoutNotShareValued(), "unlend: the payout was not the burned shares' value at L");
        assertFalse(handler.sawPrincipalDebitMismatch(), "unlend: the reported debit differs from the position delta");
        assertFalse(handler.sawBurnNotExactlyRequested(), "unlendShares: the burn was not exactly the shares named");
        assertFalse(
            handler.sawPrincipalDebitBelowShareBacking(),
            "unlend: the debit landed BELOW the burned shares' pro-rata principal"
        );
        assertFalse(handler.sawLendPulledMoreThanOffered(), "lend: the pull exceeded the offer");
        assertFalse(handler.sawLendCreditMismatch(), "lend: the credit differs from the returned mint/pull");
        assertFalse(handler.sawGatedExitMovedMoney(), "unlend: a REVERTED exit still moved the supplier's wallet");
    }

    /// @notice No way of splitting one withdrawal into two dominates taking it in a single call — in shares burned,
    /// in principal released, or in held value.
    /// @dev Evaluated INSIDE {SupplyShareHandler.h_unlendAssetsSlicedVsSingle}: it is a two-path delta, not committed
    /// state, so it cannot be a `view` predicate over storage. What is asserted here is the LATCH, in this
    /// contract's frame where a revert IS a failure — see the handler docblock for why the handler may not assert.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_slicingNeverDominatesTheSingleCall() public view {
        if (
            handler.sawSlicingBurnsFewerShares() || handler.sawSlicingReleasesLessPrincipal()
                || handler.sawProbePaidOtherThanNamed() || handler.sawSlicingHeldValueGain()
                || handler.sawPathOutdrawsEntitlement() || handler.sawProbeSnapshotLost()
        ) {
            string memory ctx = _probeContext();
            // ordered so a broken MECHANISM reads as such, instead of masquerading as an arithmetic violation
            assertFalse(
                handler.sawProbeSnapshotLost(), string.concat("probe: the discarded path was not rolled back", ctx)
            );
            assertFalse(
                handler.sawSlicingBurnsFewerShares(),
                string.concat("slicing burned FEWER shares than the single call", ctx)
            );
            assertFalse(
                handler.sawSlicingReleasesLessPrincipal(),
                string.concat("slicing released LESS principal than the single call", ctx)
            );
            assertFalse(
                handler.sawProbePaidOtherThanNamed(),
                string.concat("a probe path's WALLET moved something other than the amount it named", ctx)
            );
            assertFalse(
                handler.sawSlicingHeldValueGain(), string.concat("slicing held MORE value than the single call", ctx)
            );
            assertFalse(
                handler.sawPathOutdrawsEntitlement(),
                string.concat("a withdrawal path out-drew the position's own valuation", ctx)
            );
        }
    }

    function afterInvariant() external {
        // NB: the fuzzer resets handler storage between runs, so these are the LAST run's counters, not campaign
        // totals
        console.log("=== supply-side coverage (proves the fuzz was not vacuous) ===");
        console.log("lend ok / gated:", handler.numLendOk(), handler.numLendGated());
        console.log("unlend ok / gated:", handler.numUnlendOk(), handler.numLentExitGated());
        console.log("one-share exits:", handler.numOneShareExit());
        console.log("borrow / repay:", handler.numBorrow(), handler.numRepay());
        console.log("swap / place / cancel / fill:", handler.numSwap(), handler.numPlace(), handler.numFill());
        console.log("collateral toggles:", handler.numCollatToggle());
        console.log("lent-on-borrow    :", handler.numLendCollatOnBorrow());
        console.log("explicit pre-action settles:", handler.numStabilized());

        console.log("=== the SECOND writer of a supply position (zero == untested) ===");
        console.log("Supplied events seen:", handler.numSuppliedEvents());
        console.log("  of which repay re-homes:", handler.numRehomeCredits());
        console.log("  of which (0,0) clamp-branch credits:", handler.numZeroShareCredits());

        console.log("=== slicing probe (unlendAssets) ===");
        console.log(
            "probes live / void / skipped:", handler.numProbeLive(), handler.numProbeVoid(), handler.numProbeSkipped()
        );
        console.log("  positions the probe seeded itself:", handler.numProbeSeeded());
        console.log("  single leg gated where slices passed:", handler.numProbeSingleGated());
        console.log("  slicing burned STRICTLY more shares:", handler.numStrictSharesGap());
        console.log("  slicing released STRICTLY more principal:", handler.numStrictRawGap());
        console.log("  slicing held STRICTLY less value:", handler.numStrictHeldGap());

        console.log("=== the vacuity switch: raw/shares == 1e18 means L never left RAY ===");
        console.log("max raw-per-share (wad):", handler.maxRawPerShareWad());
        console.log("max L0 / L1:", handler.maxSupplyIndex0(), handler.maxSupplyIndex1());

        // THE NON-VACUITY FLOOR IS NOT ASSERTED HERE. Counters that span a campaign can only be banked in the cheatcode
        // ENV map, the one accumulator that survives the state-DB revert foundry does between runs. That map is
        // PROCESS-global, and this contract's test functions run concurrently off one `setUp` call each, every one of
        // which zeroes it: the number read here would be whatever the process banked since the most recent sibling
        // started, not what this campaign measured. A per-RUN floor is no substitute (the corpus engine replays
        // one-call sequences, and a strict gap is a
        // coin flip per live probe), so the floor lives in
        // {test_theSlicingProbeSeparatesTheTwoPathsOnADeterministicWalk}, which reaches the remainder regime by
        // construction. What stays here is the table above: a class stuck at zero across runs is the signal.
        console.log("=== backing (BackingSurplusOracle): see the aggregates invariant for what is asserted ===");
        console.log("X0 / X1:");
        console.logInt(_X(true));
        console.logInt(_X(false));
        console.log("margin0 / margin1:");
        console.logInt(_margin(true));
        console.logInt(_margin(false));
        _checkIdentity("afterInvariant");
    }

    /* ─────────────────────────── deterministic anchors
    ─────────────────────────── */

    /// @notice COVERAGE FLOOR, off the fuzzer so it cannot flake: the borrow handlers still plant LENT-collateral
    /// loans of their own. `borrow` no longer takes a lend flag — the opt-in is a separate owner-only call that can
    /// refuse — so the ladder could silently produce an all-custody book, and then
    /// {UniPoolPairRepay._rehomeCollateral} (the SECOND writer of a supply position, and the whole reason
    /// {h_borrowLadder} exists) would never run in the campaign.
    /// @dev {test_theBorrowLadderStillPlantsLentCollateralLoans}'s walk on a curve that lends at no tick past its tick
    /// buffer: every borrow is refused, so no lent-collateral budget is occupied.
    function _assertTheLadderOpensNoLoan(string memory why) internal {
        handler.h_lend(0, true, 60e18);
        handler.h_lend(1, false, 60e18);
        for (uint256 i; i < 6; i++) {
            handler.h_borrow(i, uint256(keccak256(abi.encode("amt", i))), i, i % 2 == 0, true);
        }
        assertEq(handler.numBorrow(), 0, why);
        assertEq(pair.ledger0().lentCollatTotal + pair.ledger1().lentCollatTotal, 0, "so no budget is occupied");
    }

    function test_theBorrowLadderStillPlantsLentCollateralLoans() public virtual {
        handler.h_lend(0, true, 60e18);
        handler.h_lend(1, false, 60e18);
        for (uint256 i; i < 6; i++) {
            handler.h_borrow(i, uint256(keccak256(abi.encode("amt", i))), i, i % 2 == 0, true);
        }
        assertGt(handler.numBorrow(), 0, "the driver could not open a loan at all");
        assertGt(handler.numLendCollatOnBorrow(), 0, "no borrow reached the LENT-collateral state");
        assertGt(pair.ledger0().lentCollatTotal + pair.ledger1().lentCollatTotal, 0, "and it occupies a budget");
    }

    /// @notice NON-VACUITY FLOOR for the differential probe, off the fuzzer so it cannot flake.
    /// @dev The `(1, 1)` anchors are load-bearing and are not a lucky draw: `h_unlendAssetsSlicedVsSingle` puts both
    /// slice amounts through `bound(seed, 1, ...)`, which returns the value verbatim when it already sits in range,
    /// so they name a ONE-WEI slice twice — a sub-share remainder on BOTH slices by construction at any `L > RAY`.
    /// The selector check is the other half: driving the handler directly stays green if the probe is ever dropped
    /// from the campaign's action set, and that silent vacuity is what the floor exists to catch.
    function test_theSlicingProbeSeparatesTheTwoPathsOnADeterministicWalk() public virtual {
        FuzzSelector[] memory targeted = targetSelectors();
        bool wired;
        for (uint256 i; i < targeted.length; i++) {
            if (targeted[i].addr != address(handler)) continue;
            for (uint256 k; k < targeted[i].selectors.length; k++) {
                if (targeted[i].selectors[k] == SupplyShareHandler.h_unlendAssetsSlicedVsSingle.selector) wired = true;
            }
        }
        assertTrue(wired, "the campaign no longer drives the differential probe at all");

        for (uint256 i; i < 6; i++) {
            handler.h_unlendAssetsSlicedVsSingle(i, i % 2 == 0, 1, 1);
        }
        for (uint256 i; i < 12; i++) {
            uint256 aSeed = uint256(keccak256(abi.encode("a", i)));
            uint256 bSeed = uint256(keccak256(abi.encode("b", i)));
            handler.h_unlendAssetsSlicedVsSingle(i, i % 2 == 0, aSeed, bSeed);
        }

        assertGt(handler.numProbeLive(), 0, "probe: not one live probe on a walk that drives it on purpose");
        assertGt(handler.numStrictSharesGap(), 0, "probe: slicing never burned strictly more shares");
        assertGt(handler.numStrictRawGap(), 0, "probe: slicing never released strictly more principal");
        assertGt(handler.numStrictHeldGap(), 0, "probe: slicing never forfeited held value");

        assertFalse(handler.sawProbeSnapshotLost(), "probe: the discarded path was not rolled back");
        assertFalse(handler.sawSlicingBurnsFewerShares(), "slicing burned FEWER shares than the single call");
        assertFalse(handler.sawSlicingReleasesLessPrincipal(), "slicing released LESS principal than the single call");
        assertFalse(handler.sawProbePaidOtherThanNamed(), "a probe path's WALLET moved something other than named");
        assertFalse(handler.sawSlicingHeldValueGain(), "slicing held MORE value than the single call");
        assertFalse(handler.sawPathOutdrawsEntitlement(), "a withdrawal path out-drew the position's own valuation");
        _check("slicing probe walk");
    }

    /// @notice Naming the SHARES makes slicing exactly neutral — cash, principal and shares all coincide with the
    /// single call. This is what the principal-keyed door could not offer.
    function test_unlendShares_slicingIsCashAndPrincipalNeutral() public virtual {
        pair.forceSupplyIndex(true, 1000 * RAY);
        address slicer = address(0xB0);
        address oneShot = address(0xB1);
        _fund(slicer, true, 3000);
        _fund(oneShot, true, 3000);

        vm.prank(slicer);
        (uint128 slicerShares,) = pair.lendAssets(true, 3000, address(0));
        vm.prank(oneShot);
        (uint128 oneShotShares,) = pair.lendAssets(true, 3000, address(0));
        assertEq(uint256(slicerShares), 3, "a 3000-wei deposit mints three shares at a 1000-wei quantum");
        assertEq(uint256(oneShotShares), 3, "the two positions must start identical");

        vm.prank(slicer);
        (uint256 cash1,) = pair.unlendShares(true, 1, address(0));
        vm.prank(slicer);
        (uint256 cash2,) = pair.unlendShares(true, 1, address(0));
        vm.prank(oneShot);
        (uint256 cashOne,) = pair.unlendShares(true, 2, address(0));

        assertEq(cash1, 1000, "one share is paid its whole grown value");
        assertEq(cash2, 1000, "and so is the second");
        assertEq(cashOne, 2000, "two shares in one call are paid the same two shares' value");
        assertEq(cash1 + cash2, cashOne, "slicing by shares pays exactly what the single call pays");

        (uint128 rawSliced, uint128 sharesSliced, uint256 leftSliced) = ip.getSupplyPosition(slicer, true);
        (uint128 rawOne, uint128 sharesOne, uint256 leftOne) = ip.getSupplyPosition(oneShot, true);
        assertEq(uint256(rawSliced), 1000, "the slices debited two whole shares' principal");
        assertEq(uint256(rawOne), 1000, "and so did the single call");
        assertEq(uint256(sharesSliced), 1, "the slices burned two of the three shares");
        assertEq(uint256(sharesOne), 1, "and so did the single call");
        assertEq(cash1 + cash2 + leftSliced, cashOne + leftOne, "held value diverged between the two paths");
        assertEq(cash1 + cash2 + leftSliced, 3000, "held value is not the whole deposit");
    }

    /// @notice The directed anchor of the fuzzed differential: on the assets door the burn still ceils, so two
    /// one-wei withdrawals destroy two whole shares to be paid the two wei a single call buys with one.
    function test_unlendAssets_slicingBurnsMoreSharesForTheSameCash() public virtual {
        pair.forceSupplyIndex(true, 1000 * RAY);
        address slicer = address(0xB2);
        address oneShot = address(0xB3);
        _fund(slicer, true, 3000);
        _fund(oneShot, true, 3000);

        vm.prank(slicer);
        pair.lendAssets(true, 3000, address(0));
        vm.prank(oneShot);
        pair.lendAssets(true, 3000, address(0));

        vm.prank(slicer);
        (uint128 burn1,) = pair.unlendAssets(true, 1, address(0));
        vm.prank(slicer);
        (uint128 burn2,) = pair.unlendAssets(true, 1, address(0));
        vm.prank(oneShot);
        (uint128 burnOne,) = pair.unlendAssets(true, 2, address(0));

        assertEq(uint256(burn1) + burn2, 2, "the two slices each ceil up to a whole share");
        assertEq(uint256(burnOne), 1, "one call for the same two wei ceils to a single share");

        (, uint128 sharesSliced, uint256 leftSliced) = ip.getSupplyPosition(slicer, true);
        (, uint128 sharesOne, uint256 leftOne) = ip.getSupplyPosition(oneShot, true);
        assertEq(uint256(sharesSliced), 1, "the slicer is down to one share");
        assertEq(uint256(sharesOne), 2, "the one-shot kept two");
        assertLt(leftSliced, leftOne, "slicing on the assets door forfeits held value for the very same cash");
        _check("unlendAssets slicing");
    }

    /// @notice The share door's own wedge, and the reason the fuzzed differential does NOT live there: naming the
    /// shares makes the burn exact, so the only thing slicing can still cost is the FLOOR on each payout — and at
    /// an index whose sub-wei part exceeds a half share, two one-share exits are paid one wei less than the single
    /// two-share exit that ends on the identical residual.
    /// @dev The seeded index is `1000.6·RAY`, so one share redeems for `1000.6` wei: `floor(1000.6)·2 == 2000`
    /// against `floor(2001.2) == 2001`. The lost wei stays in the pair as un-reserved backing — {_check} is what
    /// proves it was forfeited and not leaked.
    function test_unlendShares_slicingForfeitsTheSubShareRemainder() public virtual {
        pair.forceSupplyIndex(true, 1000 * RAY + RAY * 6 / 10);
        address slicer = address(0xB4);
        address oneShot = address(0xB5);
        _fund(slicer, true, 4000);
        _fund(oneShot, true, 4000);

        vm.prank(slicer);
        pair.lendAssets(true, 4000, address(0));
        vm.prank(oneShot);
        pair.lendAssets(true, 4000, address(0));

        vm.prank(slicer);
        (uint256 cash1,) = pair.unlendShares(true, 1, address(0));
        vm.prank(slicer);
        (uint256 cash2,) = pair.unlendShares(true, 1, address(0));
        vm.prank(oneShot);
        (uint256 cashOne,) = pair.unlendShares(true, 2, address(0));

        assertEq(cash1 + cash2, 2000, "each sliced share floored its own sub-wei remainder away");
        assertEq(cashOne, 2001, "the single call floored once and kept the wei");
        assertLt(cash1 + cash2, cashOne, "the share door's slicing wedge is gone");

        (, uint128 sharesSliced, uint256 leftSliced) = ip.getSupplyPosition(slicer, true);
        (, uint128 sharesOne, uint256 leftOne) = ip.getSupplyPosition(oneShot, true);
        assertEq(uint256(sharesSliced), uint256(sharesOne), "the two paths did not end on the same residual");
        assertEq(leftSliced, leftOne, "same shares, same valuation: the whole gap is the payout floor");
        assertLt(cash1 + cash2 + leftSliced, cashOne + leftOne, "held value did not separate");
        _check("unlendShares slicing");
    }

    /// @notice The two exit doors agree bit for bit on a FULL exit: naming every share and naming the position's
    /// whole valuation land on the same `sharesOut == pos.shares` branch of
    /// {UniPoolPairSupply._principalFollowing}, pay the same cash, and leave the same nothing behind.
    function test_unlendSharesAndUnlendAssets_agreeOnAFullExit() public virtual {
        pair.forceSupplyIndex(true, 1000 * RAY);
        address viaShares = address(0xC0);
        address viaAssets = address(0xC1);
        _fund(viaShares, true, 3000);
        _fund(viaAssets, true, 3000);
        vm.prank(viaShares);
        pair.lendAssets(true, 3000, address(0));
        vm.prank(viaAssets);
        pair.lendAssets(true, 3000, address(0));

        (uint128 raw, uint128 held, uint256 value) = ip.getSupplyPosition(viaShares, true);
        vm.prank(viaShares);
        (uint256 cashShares, uint128 debitShares) = pair.unlendShares(true, held, address(0));
        vm.prank(viaAssets);
        (uint128 burnAssets, uint128 debitAssets) = pair.unlendAssets(true, uint128(value), address(0));

        assertEq(uint256(burnAssets), uint256(held), "naming the whole valuation burned a different share count");
        assertEq(cashShares, value, "the share door paid something other than the position's valuation");
        assertEq(uint256(debitAssets), uint256(debitShares), "the two doors debited different principals");
        assertEq(uint256(debitShares), uint256(raw), "the full exit did not release the whole principal");

        (uint128 rawS, uint128 sharesS, uint256 valueS) = ip.getSupplyPosition(viaShares, true);
        (uint128 rawA, uint128 sharesA, uint256 valueA) = ip.getSupplyPosition(viaAssets, true);
        assertEq(uint256(rawS) + sharesS + valueS, 0, "the share door left a residue behind");
        assertEq(uint256(rawA) + sharesA + valueA, 0, "the assets door left a residue behind");
    }

    /// @notice At the genesis index a deposit and its immediate full withdrawal close the wallet bit-identically —
    /// and the two ways of saying so COINCIDE, which is exactly why a suite that only ever runs here proves nothing.
    /// @dev At `L == RAY` the share quantum is one wei, so `booked == offered`, nothing is forfeited, and the
    /// security statement (`received <= offered`) is as tight as the exactness oracle (`received == booked`). This
    /// is the baseline, not the test — {test_lendUnlend_atAGrownIndexReturnsTheShareImageNotTheOffer} is where the
    /// three separate.
    function test_lendUnlend_atTheGenesisIndexTheOfferAndThePullCoincide() public virtual {
        pair.forceSupplyIndex(true, RAY);
        address who = address(0xD0);
        uint128 offered = 1e18;
        _fund(who, true, offered);
        uint256 walletBefore = token0.balanceOf(who);

        vm.prank(who);
        (uint128 minted, uint128 booked) = pair.lendAssets(true, offered, address(0));
        assertEq(uint256(minted), uint256(offered), "at L == RAY one wei buys exactly one share");
        assertEq(uint256(offered - booked), 0, "at L == RAY there is no sub-share remainder to forfeit");

        (uint128 raw, uint128 held, uint256 value) = ip.getSupplyPosition(who, true);
        uint256 indexBefore = pair.ledger0().supplyIndex;
        vm.prank(who);
        (uint256 received, uint128 debited) = pair.unlendShares(true, held, address(0));

        // L is monotone-UP, so equality proves it never moved at any instant inside the round trip
        assertEq(pair.ledger0().supplyIndex, indexBefore, "L moved during an in-block round trip");
        assertLe(received, uint256(offered), "the round trip returned MORE than it was offered");
        assertEq(received, uint256(booked), "the round trip was not value-exact");
        assertEq(received, value, "the payout diverged from the position's own valuation");
        assertEq(uint256(debited), uint256(raw), "the full exit debited something other than the whole principal");
        assertEq(token0.balanceOf(who), walletBefore, "the wallet did not close at its opening value");
    }

    /// @notice At a grown index the round trip returns the BOOKED share image, not the offer — and the gap between
    /// those two statements is the size of a bug that a `received <= offered` check alone would wave through.
    /// @dev At `L = 1000·RAY` the share quantum is 1000 wei: a 3500-wei offer buys 3 whole shares, the position
    /// books their 3000-wei image, and the remaining 500 wei is DEPOSITED ANYWAY and forfeited — ERC-4626 `deposit`
    /// semantics ({UniPoolPairSupplyIndex}'s rounding doctrine: credits round DOWN, and the depositor's loss is
    /// bounded by one share, `L/RAY` raw units). `received <= offered` therefore carries 500 wei of headroom HERE —
    /// an exit over-paying by 499 wei would satisfy it — while `received == booked` catches the first wei. Both
    /// lines are kept, with distinct messages, on purpose: a legitimate future rounding change that costs the
    /// exiter a wei must relax the exactness message ALONE and never the extraction bound.
    function test_lendUnlend_atAGrownIndexReturnsTheShareImageNotTheOffer() public virtual {
        pair.forceSupplyIndex(true, 1000 * RAY);
        address who = address(0xD1);
        uint128 offered = 3500;
        _fund(who, true, offered);
        uint256 walletBefore = token0.balanceOf(who);

        vm.prank(who);
        (uint128 minted, uint128 booked) = pair.lendAssets(true, offered, address(0));
        assertEq(uint256(minted), 3, "3500 wei buys three WHOLE shares at a 1000-wei quantum");
        assertEq(uint256(booked), 3000, "amount_ is the shares' exact image, rounded DOWN");
        assertEq(uint256(offered - booked), 500, "500 wei of sub-share remainder");
        assertEq(walletBefore - token0.balanceOf(who), uint256(offered), "the WHOLE offer was pulled");

        (uint128 raw, uint128 shares, uint256 value) = ip.getSupplyPosition(who, true);
        assertEq(uint256(shares), uint256(minted), "the position booked something other than the mint");
        assertEq(value, uint256(booked), "L unmoved: a just-made deposit is worth exactly what it booked");

        uint256 indexBefore = pair.ledger0().supplyIndex;
        vm.prank(who);
        (uint256 received, uint128 debited) = pair.unlendShares(true, shares, address(0));

        assertEq(pair.ledger0().supplyIndex, indexBefore, "L moved during an in-block round trip");
        // the property, carrying 500 wei of slack right here
        assertLe(received, uint256(offered), "the round trip returned MORE than it was offered");
        // the oracle, zero slack in either direction
        assertEq(received, uint256(booked), "the round trip was not value-exact");
        assertEq(received, value, "the payout diverged from the position's own valuation");
        assertEq(uint256(debited), uint256(raw), "the full exit debited something other than the whole principal");
        // the wallet closes 500 wei DOWN, not level: that is the forfeited remainder, and it is exactly the
        // difference between the offer and the share image — nothing else went missing.
        assertEq(
            walletBefore - token0.balanceOf(who),
            uint256(offered - booked),
            "the round trip cost the depositor something other than the sub-share remainder"
        );
        assertLt(uint256(offered - booked), pair.ledger0().supplyIndex / RAY, "the loss exceeds one share price");

        (raw, shares, value) = ip.getSupplyPosition(who, true);
        assertEq(uint256(raw) + shares + value, 0, "a residue survived a full exit");
    }

    /* ─────────────────────────── helpers
    ─────────────────────────── */

    function _fund(address who, bool isToken0, uint128 amount) internal {
        MockERC20 tok = isToken0 ? token0 : token1;
        tok.mint(who, amount);
        vm.prank(who);
        tok.approve(address(pair), type(uint256).max);
    }

    function _sumPositions(bool isToken0) internal view returns (uint256 raw_, uint256 shares_) {
        uint256 n = handler.supplierCount();
        for (uint256 i = 0; i < n; i++) {
            (uint128 raw, uint128 shares,) = ip.getSupplyPosition(handler.supplierAt(i), isToken0);
            raw_ += raw;
            shares_ += shares;
        }
    }

    function _probeContext() internal view returns (string memory ctx_) {
        ProbeFrame memory f = handler.lastProbe();
        ctx_ = string.concat(" | side=", f.isToken0 ? "token0" : "token1", " L=", vm.toString(f.index));
        ctx_ = string.concat(ctx_, " raw=", vm.toString(uint256(f.rawStart)));
        ctx_ = string.concat(ctx_, " shares=", vm.toString(uint256(f.sharesStart)));
        ctx_ = string.concat(ctx_, " value=", vm.toString(f.valueStart));
        ctx_ = string.concat(ctx_, " a=", vm.toString(uint256(f.a)), " b=", vm.toString(uint256(f.b)));
        ctx_ = string.concat(ctx_, " sliced=", vm.toString(f.cashSliced), "/", vm.toString(f.rawSliced));
        ctx_ = string.concat(ctx_, "/", vm.toString(f.sharesSliced), "/", vm.toString(f.leftSliced));
        ctx_ = string.concat(ctx_, " single=", vm.toString(f.cashOne), "/", vm.toString(f.rawOne));
        ctx_ = string.concat(ctx_, "/", vm.toString(f.sharesOne), "/", vm.toString(f.leftOne));
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 96
/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairSupplyShareAccountingInvariantCeilingCurveTest is UniPoolPairSupplyShareAccountingInvariantTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }

    function test_theBorrowLadderStillPlantsLentCollateralLoans() public override {
        _assertTheLadderOpensNoLoan("the ceiling curve lends at no tick past the 1 % tick buffer");
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 96
/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairSupplyShareAccountingInvariantCeilingCurveBasisPointTest is
    UniPoolPairSupplyShareAccountingInvariantTest
{
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 100;
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedCeilingCurvePairCreationConfig();
    }
}
