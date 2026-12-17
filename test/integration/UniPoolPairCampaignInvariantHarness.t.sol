// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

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
    Order,
    PairToken,
    RepayParams,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { FrontingCeilingArms } from "./FrontingCeilingArms.t.sol";
import { LenderProtectionHandler } from "./UniPoolPairLenderProtectionInvariant.t.sol";
import { UniPoolPairLentValueMeter } from "./UniPoolPairLentValueMeter.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @notice One leg of the lent-collateral equivalence probe: whether the close ran, the cash it returned, and the
/// part of the release that RE-HOMED into a supply position instead of paying cash.
struct Leg {
    bool ok;
    uint256 cash;
    uint256 rehome;
}

/// @notice The probe's verdict. `gated` means one exit was unavailable (the opt-out is parked-fenced and
/// cap-gated where a straight repay is not); `rehomed` means the release did not pay cash, which is the documented
/// past-the-cap branch where the two exits are NOT claimed to agree.
struct EquivProbe {
    bool ran;
    bool gated;
    bool rehomed;
    uint256 cashA;
    uint256 cashB;
}

/// @title The campaign driver: {LenderProtectionHandler}'s action space plus further surfaces.
/// @notice EXTENDS the family's existing handler rather than forking it — borrow / lend / unlend / place / cancel /
/// collect / fillTick / swap / liquidate / mint / burn / warp all come from the parent unchanged. What is added here is
/// what nothing else in the family drives: the explicit `lendCollateral` opt-in, a PARTIAL and a FULL repay as separate
/// action classes, `flashLoan`, a price shock big enough to actually put loans
/// under water, and the two probes that carry per-action properties which a state predicate cannot express —
/// "a full repay is never blocked" and "the two lent-collateral exits agree".
///
/// Every probe RECORDS its verdict in handler storage and asserts NOTHING. Asserting inside a handler that runs
/// under `fail-on-revert = false` is silent death: forge-std's assertions revert, and the fuzzer swallows the
/// revert. The `invariant_` functions on the harness read these counters and assert there, where a failure is real.
contract UniPoolPairCampaignHandler is LenderProtectionHandler, IUniPoolFlashBorrower {
    using FixedPointMathLib for uint256;

    uint256 public numRepayFull;
    uint256 public numRepayFullRehomed;
    uint256 public numRepayPartial;
    uint256 public numLendCollatOptIn;
    uint256 public numLendCollatOptInRefused;
    uint256 public numFlash;
    uint256 public numFlashRefused;
    uint256 public numLiquidationTicks;
    uint256 public numPriceShock;
    /// @notice Full LENT-collateral closes taken while the loan carried a stored opt-in wedge. A driver that never
    /// reaches it makes every lent-collateral assertion below vacuous, so it is a first-class coverage class.
    uint256 public numWedgedLentClose;
    uint256 public numEquivProbes;
    uint256 public numEquivGated;
    uint256 public numEquivRehomed;
    uint256 public numMoveLoanTick;
    uint256 public numMoveLoanTickRefused;
    uint256 public numMoveLentLoanBatched;

    bytes4 internal constant LENT_LOAN_MOVE_BATCH = bytes4(keccak256("lentLoanMoveBatch()"));

    /// @notice The full-repay guarantee, instrumented: a full close of a LIVE loan that reverted. Any value but zero is
    /// a breach, and the four fields beside it are the state it broke on.
    uint256 public fullRepayBlocked;
    bytes4 public fullRepayBlockedSelector;
    uint256 public fullRepayBlockedAmount;
    uint256 public fullRepayBlockedCollateral;
    bool public fullRepayBlockedWasLent;

    /// @notice 840f8f66f's guarantee, instrumented: probes where both exits ran, neither re-homed, and the two
    /// payouts differed. `equivWorstGap` is the largest wei gap seen.
    uint256 public equivMismatches;
    uint256 public equivWorstGap;
    uint256 public equivLastCashA;
    uint256 public equivLastCashB;

    constructor(UniPoolPairFillHarness p, MockERC20 t0, MockERC20 t1) LenderProtectionHandler(p, t0, t1) { }

    function _listTheDesignedRefusals() internal override {
        bytes memory borrowRefusals = abi.encodePacked(
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector,
            IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
            IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector,
            IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector,
            IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector,
            IUniPoolPairCore.UniPoolPairInvalidTick.selector,
            IUniPoolPairCore.UniPoolPairLoanLiquidated.selector
        );
        _listRefusals(LenderProtectionHandler.h_borrow.selector, borrowRefusals);
        _listRefusals(this.h_borrowLadderBounded.selector, borrowRefusals);
        _listRefusals(this.h_optInAndCloseInOneBlock.selector, borrowRefusals);
        _listRefusals(
            this.h_lendCollateral.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairLoanLiquidated.selector,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector,
                IUniPoolPairCore.UniPoolPairLoanNotFound.selector
            )
        );
        _listRefusals(
            LenderProtectionHandler.h_unlendCollateral.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairLoanLiquidated.selector,
                IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector,
                IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                IUniPoolPairCore.UniPoolPairLoanNotFound.selector
            )
        );
        _listRefusals(
            this.h_moveLoanTick.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector,
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector,
                IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector,
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                IUniPoolPairCore.UniPoolPairInvalidTick.selector,
                IUniPoolPairCore.UniPoolPairLoanLiquidated.selector
            )
        );
        _listRefusals(
            LENT_LOAN_MOVE_BATCH,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairLoanLiquidated.selector,
                IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector,
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector,
                IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector,
                IUniPoolPairCore.UniPoolPairInvalidTick.selector,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
            )
        );
        _listRefusals(
            this.h_repayPartial.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector
            )
        );
        _listRefusals(
            LenderProtectionHandler.h_lend.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
            )
        );
        _listRefusals(
            LenderProtectionHandler.h_unlend.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
            )
        );
        _listRefusals(
            LenderProtectionHandler.h_placeOrder.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairOrderWouldCross.selector,
                IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector,
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector
            )
        );
        _listRefusals(
            this.h_collectOrderResolved.selector,
            abi.encodePacked(IUniPoolPairCore.UniPoolPairNothingToCollect.selector)
        );
        bytes memory spreadRefusal = _v().getSwapPriceToleranceBps() == type(uint16).max
            ? bytes("")
            : abi.encodePacked(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        bytes memory fillRefusals = abi.encodePacked(
            IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
            IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
            spreadRefusal
        );
        _listRefusals(LenderProtectionHandler.h_fillTick.selector, fillRefusals);
        _listRefusals(this.h_fillTickAtRestingWall.selector, fillRefusals);
        bytes memory swapRefusals = abi.encodePacked(
            IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
            IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
            spreadRefusal
        );
        _listRefusals(LenderProtectionHandler.h_swap.selector, swapRefusals);
        _listRefusals(LenderProtectionHandler.h_swapWithHint.selector, swapRefusals);
        _listRefusals(this.h_priceShock.selector, swapRefusals);
        _listRefusals(
            LenderProtectionHandler.h_mint.selector,
            abi.encodePacked(IUniPoolPairCore.UniPoolPairLiquidationParked.selector)
        );
        _listRefusals(
            LenderProtectionHandler.h_burn.selector,
            abi.encodePacked(
                IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector,
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector,
                IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
            )
        );
        bytes memory skimRefusals = abi.encodePacked(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        _listRefusals(this.h_skimSurplus.selector, skimRefusals);
        _listRefusals(this.skimNow.selector, skimRefusals);
    }

    /* ─────────────────────────── ghost readers (the per-tick
    twin invariant) ─────────────────────────── */

    function loanCount() external view returns (uint256 count_) {
        count_ = loans.length;
    }

    function loanAt(uint256 i) external view returns (LoanId id_) {
        id_ = loans[i];
    }

    function orderCount() external view returns (uint256 count_) {
        count_ = orderIds.length;
    }

    function orderAt(uint256 i) external view returns (uint256 id_) {
        id_ = orderIds[i];
    }

    /* ─────────────────────────── the added actions
    ─────────────────────────── */

    /// @dev The opt-in as its OWN action, on a loan that already exists: `borrow` admits pure custody, and a loan
    /// can be opted in long after it opened, when the shared budget looks nothing like it did at admission.
    function h_lendCollateral(uint256 idxSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        try pair.lendCollateral(loans[i], LoanBook.batchOf(address(pair), loans[i])) returns (bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            numLendCollatOptIn++;
        } catch (bytes memory err) {
            numLendCollatOptInRefused++;
            _refused(err);
        }
    }

    function h_moveLoanTick(uint256 idxSeed, int256 deltaSeed) external act {
        if (loans.length == 0) return;
        LoanId id = loans[bound(idxSeed, 0, loans.length - 1)];
        LoanInfo memory ln = _v().getLoan(id);
        if (ln.owner != address(this)) return;
        MoveLoanTickParams memory params = _moveParams(id, ln.tick, deltaSeed);
        if (!ln.isLent) {
            try pair.moveLoanTick(params, LoanBook.batchOf(address(pair), params.loanId)) returns (
                uint128, bytes memory lbBatch2
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
                numMoveLoanTick++;
            } catch (bytes memory err) {
                numMoveLoanTickRefused++;
                _refused(err);
            }
            return;
        }
        Action[] memory actions = new Action[](3);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(id) });
        actions[1] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) });
        actions[2] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(id) });
        Delegation memory lbDelegation3 = Delegation({
            actions: actions, executor: address(0), nonce: 0, deadline: uint40(vm.getBlockTimestamp()), reusable: false
        });
        try pair.executeFor(
            address(this), lbDelegation3, "", LoanBook.batchesFor(address(pair), lbDelegation3)
        ) returns (
            bytes[] memory lbBatches3
        ) {
            LoanBook.keepAll(address(pair), lbBatches3);
            numMoveLoanTick++;
            numMoveLentLoanBatched++;
        } catch (bytes memory err) {
            numMoveLoanTickRefused++;
            _refusedAs(LENT_LOAN_MOVE_BATCH, err);
        }
    }

    function _moveParams(LoanId id, int24 tick, int256 deltaSeed)
        internal
        pure
        returns (MoveLoanTickParams memory params_)
    {
        int256 delta = bound(deltaSeed, -20, 40);
        params_ = MoveLoanTickParams({
            loanId: id,
            tick: int16(int256(tick) + (delta == 0 ? int256(1) : delta)),
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: ""
        });
    }

    function h_repayPartial(uint256 idxSeed, uint256 fracSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        LoanInfo memory ln = _v().getLoan(loans[i]);
        if (ln.owner != address(this) || ln.amount < 4) return;
        _fundDebt(ln);
        RepayParams memory lbRepay4 = _repayParams(loans[i], uint128(bound(fracSeed, 1, ln.amount / 2)));
        try pair.repay(lbRepay4, LoanBook.batchOf(address(pair), lbRepay4.loanId)) returns (
            bool, uint256, bytes memory lbBatch4
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
            numRepay++;
            numRepayPartial++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    /// @dev Closing the debt is NEVER blocked, whatever the liquidity state — worst case the whole
    /// collateral stack re-homes as shares instead of paying cash. The loan is funded first and the deadline is
    /// live, so the only revert reasons left are the protocol's own; every one of them is a breach and is recorded
    /// with its selector. `success_ == false` is NOT a breach: the interface defines it as "was liquidated".
    function h_repayFull(uint256 idxSeed) external act {
        if (loans.length == 0) return;
        _closeInFullAndRecord(bound(idxSeed, 0, loans.length - 1));
    }

    /// @dev A fresh loan opted into the lend budget and closed IN THE SAME BLOCK: the close releases the wedge at the
    /// very index the opt-in floored at. Same close path, same recording, only the timing is chosen.
    function h_optInAndCloseInOneBlock(uint256 amtSeed, uint256 marginSeed, bool isToken0) external act {
        uint256 before = loans.length;
        _tryBorrowOne(
            isToken0,
            uint128(bound(amtSeed, _raw(isToken0, 1e15), _raw(isToken0, 200e18))),
            int16(int256(bound(marginSeed, 1, 40))),
            true
        );
        if (loans.length == before) return;
        _closeInFullAndRecord(loans.length - 1);
    }

    /// @dev The shared full-close body: fund, snapshot the wedge and the re-home baseline, close, record. Any
    /// revert is a breach and is stored with its selector and the loan it broke on.
    function _closeInFullAndRecord(uint256 i) internal {
        LoanInfo memory ln = _v().getLoan(loans[i]);
        if (ln.owner != address(this) || ln.amount == 0) return;
        _fundDebt(ln);
        bool wedged = _wedge(ln) > 0;
        (, uint256 rawBefore) = _collateralClaim(!ln.isToken0);
        RepayParams memory lbRepay5 = _repayParams(loans[i], ln.amount);
        try pair.repay(lbRepay5, LoanBook.batchOf(address(pair), lbRepay5.loanId)) returns (
            bool ok, uint256, bytes memory lbBatch5
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
            numRepay++;
            numRepayFull++;
            if (ok && ln.isLent && wedged) numWedgedLentClose++;
            (, uint256 rawAfter) = _collateralClaim(!ln.isToken0);
            if (rawAfter > rawBefore) numRepayFullRehomed++;
        } catch (bytes memory e) {
            fullRepayBlocked++;
            fullRepayBlockedSelector = e.length >= 4 ? bytes4(e) : bytes4(0);
            fullRepayBlockedAmount = ln.amount;
            fullRepayBlockedCollateral = ln.collateral;
            fullRepayBlockedWasLent = ln.isLent;
        }
    }

    function h_flash(uint256 amtSeed, bool isToken0) external act {
        address tok = isToken0 ? address(token0) : address(token1);
        uint256 maxFlash = _v().maxFlashLoan(tok);
        if (maxFlash < _raw(isToken0, 1e15)) return;
        try pair.flashLoan(tok, bound(amtSeed, _raw(isToken0, 1e15), maxFlash), "") {
            numFlash++;
        } catch (bytes memory err) {
            numFlashRefused++;
            _refused(err);
        }
    }

    address public constant SKIM_RECIPIENT = address(0x5C1A);

    uint256 public numSkim;
    uint256 public numSkimNonZero;
    uint256 public numSkimRefused;
    uint256 public skimBreaches;
    bytes32 public skimBreachTag;
    uint256 public windDownFailures;
    bytes4 public windDownFailureSelector;
    uint256 public numWindDownExits;
    uint256[5] public skimBreachValues;

    struct SkimRead {
        int256 ownerless;
        uint256 skimmable;
        uint256 recipient;
        uint256 maxAmount;
    }

    function h_skimSurplus(bool isToken0, uint256 maxSeed) external act {
        if (numSkim * 4 > numBorrow + numLend + numPlace + numSwap + numRepay + numMint + numBurn + numFill) return;
        _skimAndCheck(isToken0, maxSeed);
    }

    function skimNow(bool isToken0, uint256 maxSeed) external act {
        _skimAndCheck(isToken0, maxSeed);
    }

    function _skimAndCheck(bool isToken0, uint256 maxSeed) internal {
        try pair.liquidate(4096) { }
        catch (bytes memory err) {
            _refused(err);
        }
        try pair.stabilize() { }
        catch (bytes memory err) {
            _refused(err);
        }
        // the skim's own preamble, run ahead of the reads so the measured skim's has nothing left to do: a zero skim
        // settles whatever the two calls above left parked, and the accrual after it applies the multiplier reset a
        // settle leaves pending when it clears a side's last debt. The reset drops the carried interest-cut fraction
        // (valued as one owed unit), which the measured skim's preamble would otherwise free and pay out
        vm.prank(address(_v().getFactory()));
        try pair.skimSurplus(isToken0, SKIM_RECIPIENT, 0) { }
        catch (bytes memory err) {
            _refused(err);
        }
        try pair.updateState() { }
        catch (bytes memory err) {
            _refused(err);
        }
        SkimRead memory r;
        r.maxAmount = maxSeed % 3 == 0 ? type(uint256).max : bound(maxSeed, 0, 1e21);
        (r.ownerless, r.skimmable) = _v().getRoundingSurplus(isToken0);
        r.recipient = (isToken0 ? token0 : token1).balanceOf(SKIM_RECIPIENT);
        vm.prank(address(_v().getFactory()));
        try pair.skimSurplus(isToken0, SKIM_RECIPIENT, r.maxAmount) returns (uint256 skimmed) {
            numSkim++;
            if (skimmed != 0) numSkimNonZero++;
            _checkSkim(isToken0, skimmed, r);
        } catch (bytes memory err) {
            numSkimRefused++;
            _refused(err);
        }
    }

    function _checkSkim(bool isToken0, uint256 skimmed, SkimRead memory r) internal {
        (int256 ownerlessAfter,) = _v().getRoundingSurplus(isToken0);
        uint256 received = (isToken0 ? token0 : token1).balanceOf(SKIM_RECIPIENT) - r.recipient;
        if (received != skimmed) {
            skimBreachValues = [received, skimmed, r.skimmable, r.maxAmount, isToken0 ? 1 : 0];
        }
        _breachIf(skimmed != FixedPointMathLib.min(r.skimmable, r.maxAmount), "skimmed != min(skimmable, max)");
        _breachIf(received != skimmed, "recipient received != skimmed");
        _breachIf(ownerlessAfter != r.ownerless - int256(skimmed), "ownerless drop != skimmed");
        vm.prank(address(_v().getFactory()));
        uint256 again = pair.skimSurplus(isToken0, SKIM_RECIPIENT, type(uint256).max);
        _breachIf(skimmed == r.skimmable && again != 0, "second skim > 0");
    }

    function _breachIf(bool breach, bytes32 tag) internal {
        if (!breach) return;
        skimBreaches++;
        skimBreachTag = tag;
    }

    function windDown() external {
        LoanId[] memory owned = OwnedLoans.ids(_v(), address(this));
        for (uint256 k = owned.length; k > 0; --k) {
            LoanId id = owned[k - 1];
            if (!_v().getIsLoanActive(id)) continue;
            LoanInfo memory ln = _v().getLoan(id);
            _fundDebt(ln);
            RepayParams memory lbRepay6 = _repayParams(id, ln.amount);
            try pair.repay(lbRepay6, LoanBook.batchOf(address(pair), lbRepay6.loanId)) returns (
                bool, uint256, bytes memory lbBatch6
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch6);
                numWindDownExits++;
            } catch (bytes memory e) {
                _windDownFailed(e);
            }
        }
        for (uint256 k = orderIds.length; k > 0; --k) {
            uint256 orderId = orderIds[k - 1];
            if (_v().getOrder(orderId).owner != address(this)) continue;
            try pair.cancelOrder(orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                numWindDownExits++;
            } catch (bytes memory e) {
                _windDownFailed(e);
            }
        }
        for (uint256 side; side < 2; ++side) {
            (, uint128 shares,) = _v().getSupplyPosition(address(this), side == 0);
            if (shares == 0) continue;
            try pair.unlendShares(side == 0, shares, address(0)) {
                numWindDownExits++;
            } catch (bytes memory e) {
                _windDownFailed(e);
            }
        }
        uint256 held = lpOf(address(pair)).balanceOf(address(this));
        if (held == 0) return;
        try pair.burn(held, address(this)) {
            numWindDownExits++;
        } catch (bytes memory e) {
            _windDownFailed(e);
        }
    }

    function _windDownFailed(bytes memory e) internal {
        windDownFailures++;
        windDownFailureSelector = e.length >= 4 ? bytes4(e) : bytes4(0);
    }

    /// @inheritdoc IUniPoolFlashBorrower
    /// @dev Approves MAX, not `amount + fee`. The exact approval is what a real borrower does, but this handler
    /// holds a standing max allowance to the pair for every OTHER action, and {MockERC20.transferFrom} only skips
    /// the decrement at `type(uint256).max` — a finite approval here is consumed to zero by the pull and every
    /// later repay / mint / swap then underflows on the allowance. That silently starved the whole walk once.
    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        MockERC20(token).mint(address(this), amount + fee);
        IERC20(token).approve(msg.sender, type(uint256).max);
    }

    /// @dev The parent's `h_swap` is bounded at 300e18 against a 2M/1M genesis — three basis points of the reserve,
    /// which never puts a loan under water. Liquidation is a required surface, so it needs a move that reaches it.
    function h_priceShock(uint256 amtSeed, bool isToken0Out) external act {
        legExempt = true;
        try pair.swap(
            SwapParams({
                amountIn: uint128(bound(amtSeed, _raw(!isToken0Out, 20_000e18), _raw(!isToken0Out, 900_000e18))),
                amountOut: 0,
                isToken0Out: isToken0Out,
                to: address(this),
                callBackData: ""
            })
        ) {
            numSwap++;
            numPriceShock++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    /// @dev The parent's `h_liquidate` counts CALLS; this one counts committed TICKS off the production return, so
    /// the coverage floor cannot be satisfied by a cascade that had nothing to do.
    function h_liquidateDeep(uint256 iterSeed) external act {
        legExempt = true;
        try pair.liquidate(bound(iterSeed, 1, 200)) returns (LiquidationResult memory r) {
            numLiquidate++;
            numLiquidationTicks += r.liquidatedTicks0 + r.liquidatedTicks1;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    /// @dev The parent's `h_borrowLadder` runs up to 70 rungs per call, which walks the loan book into the
    /// thousands and makes the per-tick twin invariant quadratic in something unbounded. Same purpose — ladder the
    /// side toward its live cap so the margin goes to zero and later exits must FRONT — bounded to 8 rungs, but
    /// with the rung SIZED OFF THE LIVE HEADROOM instead of a 25e18 constant: on this fixture's 2M/1M genesis a
    /// fixed rung tops out around 0.2% utilization and the whole fronting/cap regime stays unreachable.
    function h_borrowLadderBounded(uint256 targetSeed, bool isToken0, bool collateralLent) external act {
        uint256 cap = pair.committedSideCap(isToken0);
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        // `bound` reverts outright when max < min, and `gross > sideCap` is a REACHABLE regime here,
        // so an unclamped ceiling kills the ladder exactly in the state it exists to reach
        uint256 target = bound(targetSeed, gross, FixedPointMathLib.max(gross, cap + _raw(isToken0, 30e18)));
        for (uint256 k; k < 8; ++k) {
            Ledger memory lc = isToken0 ? pair.ledger0() : pair.ledger1();
            uint256 cur = uint256(lc.totalBorrowed) + lc.frontedYield;
            if (cur >= target) break;
            _tryBorrowOne(isToken0, _ladderRung(isToken0, target - cur), int16(int256(6 + k)), collateralLent);
        }
    }

    function _ladderRung(bool isToken0, uint256 remaining) internal view returns (uint128 rung_) {
        uint256 rung = FixedPointMathLib.min(remaining / 4 + _raw(isToken0, 1e18), _raw(isToken0, 120_000e18));
        rung_ = uint128(FixedPointMathLib.min(remaining, rung));
    }

    function h_cancelOrderResolved(uint256 idxSeed) external act {
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[bound(idxSeed, 0, orderIds.length - 1)];
        if (_v().getOrder(orderId).owner != address(this)) return;
        try pair.cancelOrder(orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            numCancel++;
        } catch (bytes memory err) {
            numLentExitGated++;
            _refused(err);
        }
    }

    function h_collectOrderResolved(uint256 idxSeed) external act {
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[bound(idxSeed, 0, orderIds.length - 1)];
        if (_v().getOrder(orderId).owner != address(this)) return;
        try pair.collectOrder(orderId, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            numCollect++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    /// @dev The parent's `h_fillTick` guesses a tick within +-10 of spot; on a book whose walls sit wherever
    /// `placeOrder` could actually admit them, most guesses hit an empty tick and the fill class quietly goes to
    /// zero — taking `collectOrder` with it, since there is then nothing to collect. This one reads a RESTING
    /// order off the ledger and fills ITS tick, on its own side.
    function h_fillTickAtRestingWall(uint256 idxSeed, uint256 amtSeed) external act {
        if (orderIds.length == 0) return;
        Order memory o = _v().getOrder(orderIds[bound(idxSeed, 0, orderIds.length - 1)]);
        if (o.owner == address(0) || o.inputAmount == 0) return;
        try pair.fillTick(
            FillTickParams({
                isToken0Out: o.inputIsToken0,
                tick: o.tick,
                amountIn: uint128(bound(amtSeed, _raw(!o.inputIsToken0, 1e15), _raw(!o.inputIsToken0, 200e18))),
                amountOut: 0,
                to: address(this)
            })
        ) {
            numFill++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    /* ─────────────────────────── the equivalence probe
    ─────────────────────────── */

    /// @dev Runs BOTH lent-collateral exits from the SAME state and compares what each returned: a straight full
    /// repay, versus `unlendCollateral` then the same full repay. Both legs are rolled back, so the probe leaves
    /// the book exactly as it found it and can run at every depth without distorting the walk.
    /// @dev `vm.revertToState` rolls back THIS contract's storage too, so every counter is written after the last
    /// revert, from values carried out in memory. Writing them inside a leg would silently erase them.
    function h_lentCollateralExitsAgree(uint256 idxSeed) external {
        _pre();
        legExempt = true;
        EquivProbe memory r = _probeEquivalence(idxSeed);
        vm.getRecordedLogs();
        _post();
        if (r.gated) {
            numEquivGated++;
        } else if (r.rehomed) {
            numEquivRehomed++;
        } else if (r.ran) {
            numEquivProbes++;
            equivLastCashA = r.cashA;
            equivLastCashB = r.cashB;
            if (r.cashA != r.cashB) {
                equivMismatches++;
                uint256 gap = r.cashA > r.cashB ? r.cashA - r.cashB : r.cashB - r.cashA;
                if (gap > equivWorstGap) equivWorstGap = gap;
            }
        }
    }

    function _probeEquivalence(uint256 idxSeed) internal returns (EquivProbe memory r_) {
        (bool found, uint256 i) = _findLentLoan(idxSeed);
        if (!found) return r_;

        LoanInfo memory ln = _v().getLoan(loans[i]);
        // funded BEFORE the snapshot so the two legs start from byte-identical balances
        _fundDebt(ln);

        Leg memory a;
        Leg memory b;
        {
            uint256 snap = vm.snapshotState();
            a = _closeAndMeasure(loans[i], ln.amount, !ln.isToken0);
            vm.revertToState(snap);
        }
        {
            uint256 snap = vm.snapshotState();
            bool optedOut;
            try pair.unlendCollateral(loans[i], LoanBook.batchOf(address(pair), loans[i])) returns (
                bytes memory lbBatch7
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch7);
                optedOut = true;
            } catch { }
            if (optedOut) b = _closeAndMeasure(loans[i], ln.amount, !ln.isToken0);
            vm.revertToState(snap);
        }

        r_.cashA = a.cash;
        r_.cashB = b.cash;
        // the opt-out is fenced (parked) and gated (at the cap) where the straight repay is not; the two exits are
        // only claimed to agree where BOTH are available, and past the cap the re-home values at the image by design
        if (!a.ok || !b.ok) {
            r_.gated = true;
        } else if (a.rehome != 0 || b.rehome != 0) {
            r_.rehomed = true;
        } else {
            r_.ran = true;
        }
    }

    function _findLentLoan(uint256 idxSeed) internal view returns (bool found_, uint256 index_) {
        uint256 n = loans.length;
        if (n == 0) return (false, 0);
        uint256 start = idxSeed % n;
        for (uint256 k; k < n; ++k) {
            uint256 i = (start + k) % n;
            LoanInfo memory c = _v().getLoan(loans[i]);
            if (c.owner == address(this) && c.isLent && c.amount > 0) return (true, i);
        }
    }

    function _closeAndMeasure(LoanId id, uint128 amount, bool collatIsT0) internal returns (Leg memory leg_) {
        (uint256 balBefore, uint256 rawBefore) = _collateralClaim(collatIsT0);
        RepayParams memory lbRepay8 = _repayParams(id, amount);
        try pair.repay(lbRepay8, LoanBook.batchOf(address(pair), lbRepay8.loanId)) returns (
            bool, uint256, bytes memory lbBatch8
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch8);
            (uint256 balAfter, uint256 rawAfter) = _collateralClaim(collatIsT0);
            leg_.ok = true;
            leg_.cash = balAfter - balBefore;
            leg_.rehome = rawAfter > rawBefore ? rawAfter - rawBefore : 0;
        } catch { }
    }

    /* ─────────────────────────── shared helpers
    ─────────────────────────── */

    function _v() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _repayParams(LoanId id, uint128 amount) internal view returns (RepayParams memory p_) {
        p_ = RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }

    /// @dev Mints the debt side whatever the loan can possibly owe, so a repay never fails for want of payment.
    function _fundDebt(LoanInfo memory ln) internal {
        uint256 m = ln.isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1();
        uint256 owed = Repay._calcAmountToRepay(ln.scaledDebt, m);
        (ln.isToken0 ? token0 : token1).mint(address(this), owed + 1e18);
    }

    function _wedge(LoanInfo memory ln) internal pure returns (uint256 wedge_) {
        wedge_ = ln.collateralWedge;
    }

    /// @dev The handler's two claims on one side: physical balance, and the raw principal of its supply position
    /// (what a re-homed release lands in).
    function _collateralClaim(bool isT0) internal view returns (uint256 balance_, uint256 raw_) {
        balance_ = (isT0 ? token0 : token1).balanceOf(address(this));
        (uint128 raw,,) = _v().getSupplyPosition(address(this), isT0);
        raw_ = raw;
    }
}

/// @title THE CAMPAIGN HARNESS — one stateful invariant suite plus one whole-cycle fuzz suite over every surface it
/// drives, runnable on demand as `forge test --match-contract UniPoolPairCampaignInvariantHarness`.
/// @notice Six properties, asserted on BOTH sides after EVERY step of the walk:
///  1. the pair is never short of backing — {BackingSurplusOracle._checkIdentity}, THE repo oracle, reused
///     rather than re-derived (a private copy can "prove" a regression it has only measured an insolvent pool for);
///  2. conservation on every LENT exit, whole-cycle, on {UniPoolPairLentValueMeter} — the instrument that values
///     each burn at the `L` in force for it and refuses to let the index move inside a measurement window;
///  3. a FULL repay is never blocked;
///  4. the two lent-collateral exits return the same wei;
///  5. the two-bucket cap holds, or the operation gave the capacity back;
///  6. the per-tick aggregates track their pool-wide twins.
///
/// @notice REAL ACCRUAL ONLY. `forceSupplyIndex` moves the index with no cash behind it, availability then caps
/// every fill and payout, and what the run measures is the cheatcode. Every index move here comes from a real
/// borrow held over a real `vm.warp` and repaid, so the yield arrives as backing the exits can actually be paid
/// from — {UniPoolPairLentValueMeter._growToken0Index} for the metered suite, and the interest curve's own
/// utilization response (base 0 / optimal 1500bps / add 18500bps at the wired defaults) under the walk's warps for
/// the stateful suite.
///
/// @notice TURNING IT UP. Every `invariant_` below carries its own `forge-config` lines; an INLINE config wins
/// over the profile and over `FOUNDRY_INVARIANT_*`, so the way to go deeper is to edit those two numbers, not the
/// environment. The default is `runs = 48, depth = 96` — 4608 driven calls per invariant, ~60s wall for the whole
/// file. Validated at `runs = 8, depth = 384` (3072 calls per invariant, ~42s) as well; depth is the axis that
/// buys new states, and it is also the expensive one, because property 6 walks the whole loan book on every check.
/// `ci.invariant.*` lines are set low so a `ci` profile run stays cheap.
///
/// @notice READING A FAILURE. `.corpus` persists a failing sequence — the corpus under
/// `.corpus/UniPoolPairCampaignInvariantHarness`, the shrunk counterexample under `.corpus/failures/` — and REPLAYS
/// it first on the next run, through this file's `afterInvariant`, which is why the run-end floors below stand down
/// on short sequences. If a run reports a failure you have already fixed, clear `.corpus` first.
contract UniPoolPairCampaignInvariantHarness is UniPoolPairLentValueMeter, FrontingCeilingArms {
    using FixedPointMathLib for uint256;

    UniPoolPairCampaignHandler internal handler;

    address internal lender = address(0x1E4D);

    /// @notice Metered cycles whose EXIT actually ran, and exits the documented lent-exit capacity gate refused.
    /// The meter's share-retiring floor is held to the first, so a run cannot pass by measuring nothing, and a
    /// refusal can never be mistaken for a closed cycle.
    uint256 internal closedCycles;
    uint256 internal gatedExits;
    /// @notice The largest gap seen between what {IUniPoolPairViews.getLentExitCapacity} quoted and what `unlend`
    /// would actually accept. Reported, not asserted: it is a parity number for the team, and a threshold picked
    /// today would be a guess.
    uint256 internal shortfallAgainstQuote;
    /// @notice How often {IUniPoolPairViews.getMaxUnlendShares} was probed against the live door, and how often it
    /// landed STRICTLY inside the position — the states where a `quote + 1` refusal is a real assertion rather
    /// than a vacuous one.
    uint256 internal exactSizerProbes;
    uint256 internal exactSizerBoundBelowFull;

    function setUp() public virtual override {
        super.setUp();

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);
        vm.prank(address(factory));
        pair.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);

        handler = new UniPoolPairCampaignHandler(pair, token0, token1);
        handler.setStabilizeFirst(true);
        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(address(handler), lpBal / 3);
        vm.stopPrank();

        targetSelector(FuzzSelector({ addr: address(handler), selectors: _selectors() }));
        targetContract(address(handler));
    }

    /// @dev The action-class weighting. Every surface appears; the repeats are the classes that
    /// have to fire OFTEN for the rarer states (a wedged lent close, a live front, a committed liquidation) to be
    /// reachable at all. `h_borrowLadder` is deliberately absent — see {UniPoolPairCampaignHandler
    /// .h_borrowLadderBounded}.
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _selectors() internal pure returns (bytes4[] memory sel_) {
        sel_ = new bytes4[](43);
        sel_[0] = LenderProtectionHandler.h_borrow.selector;
        sel_[1] = LenderProtectionHandler.h_borrow.selector;
        sel_[2] = LenderProtectionHandler.h_borrow.selector;
        sel_[3] = UniPoolPairCampaignHandler.h_borrowLadderBounded.selector;
        sel_[4] = UniPoolPairCampaignHandler.h_lendCollateral.selector;
        sel_[5] = UniPoolPairCampaignHandler.h_lendCollateral.selector;
        sel_[6] = LenderProtectionHandler.h_unlendCollateral.selector;
        sel_[7] = UniPoolPairCampaignHandler.h_repayPartial.selector;
        sel_[8] = UniPoolPairCampaignHandler.h_repayFull.selector;
        sel_[9] = UniPoolPairCampaignHandler.h_repayFull.selector;
        sel_[10] = LenderProtectionHandler.h_lend.selector;
        sel_[11] = LenderProtectionHandler.h_lend.selector;
        sel_[12] = LenderProtectionHandler.h_lend.selector;
        sel_[13] = LenderProtectionHandler.h_lend.selector;
        sel_[14] = LenderProtectionHandler.h_unlend.selector;
        sel_[15] = LenderProtectionHandler.h_unlend.selector;
        sel_[16] = LenderProtectionHandler.h_placeOrder.selector;
        sel_[17] = LenderProtectionHandler.h_placeOrder.selector;
        sel_[18] = LenderProtectionHandler.h_placeOrder.selector;
        sel_[19] = LenderProtectionHandler.h_placeOrder.selector;
        sel_[20] = UniPoolPairCampaignHandler.h_cancelOrderResolved.selector;
        sel_[21] = UniPoolPairCampaignHandler.h_collectOrderResolved.selector;
        sel_[22] = UniPoolPairCampaignHandler.h_fillTickAtRestingWall.selector;
        sel_[23] = LenderProtectionHandler.h_swap.selector;
        sel_[24] = LenderProtectionHandler.h_swap.selector;
        sel_[25] = LenderProtectionHandler.h_swap.selector;
        sel_[26] = UniPoolPairCampaignHandler.h_priceShock.selector;
        sel_[27] = LenderProtectionHandler.h_mint.selector;
        sel_[28] = LenderProtectionHandler.h_burn.selector;
        sel_[29] = UniPoolPairCampaignHandler.h_flash.selector;
        sel_[30] = UniPoolPairCampaignHandler.h_liquidateDeep.selector;
        sel_[31] = UniPoolPairCampaignHandler.h_lentCollateralExitsAgree.selector;
        sel_[32] = LenderProtectionHandler.h_warp.selector;
        sel_[33] = LenderProtectionHandler.h_fillTick.selector;
        sel_[34] = UniPoolPairCampaignHandler.h_optInAndCloseInOneBlock.selector;
        sel_[35] = UniPoolPairCampaignHandler.h_optInAndCloseInOneBlock.selector;
        sel_[36] = UniPoolPairCampaignHandler.h_skimSurplus.selector;
        sel_[37] = UniPoolPairCampaignHandler.h_moveLoanTick.selector;
        sel_[38] = UniPoolPairCampaignHandler.h_moveLoanTick.selector;
        sel_[39] = UniPoolPairCampaignHandler.h_moveLoanTick.selector;
        sel_[40] = UniPoolPairCampaignHandler.h_moveLoanTick.selector;
        sel_[41] = LenderProtectionHandler.h_swapWithHint.selector;
        sel_[42] = LenderProtectionHandler.h_swapWithHint.selector;
    }

    /// @inheritdoc BackingSurplusOracle
    function _oraclePair() internal view override returns (UniPoolPairFillHarness) {
        return pair;
    }

    /// @inheritdoc BackingSurplusOracle
    function _oracleToken(bool isT0) internal view override returns (MockERC20) {
        return isT0 ? token0 : token1;
    }

    function _v() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    /* ══════════════════ 1. the pair is never short of backing
    ══════════════════ */

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_1_backingIsNeverShort() public {
        _checkIdentity("campaign walk");
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_8_skimTakesOnlyWhatNobodyIsOwed() public {
        assertEq(handler.skimBreaches(), 0, string(abi.encodePacked(handler.skimBreachTag())));
        for (uint256 i; i < 2; ++i) {
            (int256 ownerless, uint256 skimmable) = _v().getRoundingSurplus(i == 0);
            int256 base = _S(i == 0);
            uint256 cash = (base > 0 ? uint256(base) : 0).zeroFloorSub(_credit(i == 0));
            uint256 expected = ownerless > 0 ? FixedPointMathLib.min(uint256(ownerless), cash) : 0;
            assertEq(skimmable, expected, "skimmable is min(ownerless, the escrow exit base - the prepaid credit)");
        }
        _checkIdentity("campaign walk with skims");
        _checkCreditCover("campaign walk with skims");
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_interestCutStaysWithinItsDriftBudget() public {
        handler.checkCutDrift();
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_9_noDoorIsRefusedWithASelectorItsListDoesNotName() public view {
        _assertNoUnlistedRefusal("campaign walk");
    }

    function _assertNoUnlistedRefusal(string memory what) internal view {
        uint256 count = handler.unlistedRefusalCount();
        string memory found;
        for (uint256 i; i < count && i < 16; ++i) {
            (bytes4 action, bytes4 refusal, uint256 seen) = handler.unlistedRefusalAt(i);
            found = string.concat(
                found,
                " [door ",
                vm.toString(abi.encodePacked(action)),
                " refusal ",
                vm.toString(abi.encodePacked(refusal)),
                " x",
                vm.toString(seen),
                "]"
            );
        }
        assertEq(count, 0, string.concat(what, ": refusals no door's list names:", found));
    }

    /* ══════════════════ 3. a full repay is never blocked
    ══════════════════ */

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_3_fullRepayIsNeverBlocked() public view {
        if (handler.fullRepayBlocked() == 0) return;
        assertEq(
            handler.fullRepayBlocked(),
            0,
            string.concat(
                "FULL REPAY BLOCKED (it never may be): count=",
                vm.toString(handler.fullRepayBlocked()),
                " selector=",
                vm.toString(handler.fullRepayBlockedSelector()),
                " loanAmount=",
                vm.toString(handler.fullRepayBlockedAmount()),
                " collateral=",
                vm.toString(handler.fullRepayBlockedCollateral()),
                " wasLent=",
                handler.fullRepayBlockedWasLent() ? "true" : "false",
                _sideDetail(true),
                _sideDetail(false)
            )
        );
    }

    /* ══════════════════ 4. the two lent-collateral exits agree
    ══════════════════ */

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_4_lentCollateralExitsReturnTheSameWei() public view {
        if (handler.equivMismatches() == 0) return;
        assertEq(
            handler.equivMismatches(),
            0,
            string.concat(
                "LENT-COLLATERAL EXITS DISAGREE (a full close and an opt-out both pay the shares' image plus the",
                " stored wedge): mismatches=",
                vm.toString(handler.equivMismatches()),
                " worstGapWei=",
                vm.toString(handler.equivWorstGap()),
                " lastStraightRepay=",
                vm.toString(handler.equivLastCashA()),
                " lastOptOutThenRepay=",
                vm.toString(handler.equivLastCashB()),
                _sideDetail(true),
                _sideDetail(false)
            )
        );
    }

    /* ══════════════════ 5. the two-bucket cap
    ══════════════════ */

    /// @notice `totalBorrowed + frontedYield <= sideCap`, or the operation gave the capacity back.
    /// @dev The literal inequality is an ADMISSION GATE, never a maintained invariant — it does not hold at all
    /// times, because every entry point runs `liquidateUntilStable` inline and a committed cascade may open a `gross >
    /// sideCap` regime, and because `swap` deliberately eats the
    /// `BPS − borrowLimitBps` / `BPS − lendBorrowBps` floors that keep a side at full utilization from freezing.
    /// So the property is asserted in the shape the family already established ({UniPoolPairCapWithLpInvariantTest}):
    /// on a voluntary, non-exempt leg, a pre-state inside the cap must STAY inside the cap, and a pre-state already
    /// in breach must not be pushed further out — past a re-home credit's rounding cut
    /// ({LenderProtectionHandler.rehomeCut0}). Asserting the raw inequality instead would fail on a known,
    /// documented, non-defect state and tell the team nothing.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_5_twoBucketCapHeldOrCapacityReturned() public view {
        if (handler.sawLiquidation() || handler.legExempt()) return;
        (uint256 excess0, uint256 excess1) = handler.excessNow();
        assertLe(
            excess0,
            handler.excess0Mid() + handler.rehomeCut0(),
            string.concat(
                "token0: a voluntary leg widened the two-bucket excess: pre=",
                vm.toString(handler.excess0Mid()),
                " post=",
                vm.toString(excess0),
                " rehomeCut=",
                vm.toString(handler.rehomeCut0()),
                " sideCap=",
                vm.toString(pair.committedSideCap(true)),
                _sideDetail(true)
            )
        );
        assertLe(
            excess1,
            handler.excess1Mid() + handler.rehomeCut1(),
            string.concat(
                "token1: a voluntary leg widened the two-bucket excess: pre=",
                vm.toString(handler.excess1Mid()),
                " post=",
                vm.toString(excess1),
                " rehomeCut=",
                vm.toString(handler.rehomeCut1()),
                " sideCap=",
                vm.toString(pair.committedSideCap(false)),
                _sideDetail(false)
            )
        );
    }

    /* ══════════════════ 6. per-tick aggregates track their pool-wide twins
    ══════════════════ */

    /// @notice `TickData.lentCollateral` / `TickData.collateralShares` on every LIVE loan tick reconstruct exactly
    /// from the loans resting in it, and their sum reconstructs the COLLATERAL side's `lentCollatTotal`.
    /// @dev The two aggregates are maintained in lockstep by hand on lend / borrow / repay / unlend / liquidate
    /// (five call sites, four libraries) and nothing in src/ ever cross-checks them; the O(1) liquidation cascade
    /// re-homes `collateralShares` verbatim, so a drift here is a cascade that mints or orphans supply shares.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_6_perTickAggregatesTrackPoolWideTwins() public view {
        uint256 n = handler.loanCount();
        LoanInfo[] memory book = new LoanInfo[](n);
        bool[] memory live = new bool[](n);
        for (uint256 i; i < n; ++i) {
            book[i] = _v().getLoan(handler.loanAt(i));
            live[i] = book[i].owner != address(0) && book[i].amount != 0
                && _v().getTickVersion(book[i].tick, book[i].isToken0) == uint232(book[i].tickVersion);
        }

        uint256 lentFrom0Ticks;
        uint256 lentFrom1Ticks;
        for (uint256 i; i < n; ++i) {
            if (!live[i] || _slotSeenBefore(book, live, i)) continue;
            (uint256 sumCollateral, uint256 sumLent, uint256 sumShares) = _slotTotals(book, live, i);
            TickData memory td = book[i].isToken0
                ? _v().getTickData0(book[i].tick, uint232(book[i].tickVersion))
                : _v().getTickData1(book[i].tick, uint232(book[i].tickVersion));
            string memory at = _slotLabel(book[i]);
            assertEq(
                td.collateral, sumCollateral, string.concat("tickData.collateral != sum of the loans' collateral @", at)
            );
            assertEq(
                td.lentCollateral,
                sumLent,
                string.concat("tickData.lentCollateral != sum of the lent loans' collateral @", at)
            );
            assertEq(
                td.collateralShares,
                sumShares,
                string.concat("tickData.collateralShares != sum of the lent loans' shares @", at)
            );
            _assertSlotDebt(td, book, live, i, at);
            if (book[i].isToken0) lentFrom0Ticks += td.lentCollateral;
            else lentFrom1Ticks += td.lentCollateral;
        }
        assertEq(
            uint256(pair.ledger1().lentCollatTotal),
            lentFrom0Ticks,
            string.concat(
                "token1 lentCollatTotal != sum over token0 loan ticks of lentCollateral: pool=",
                vm.toString(uint256(pair.ledger1().lentCollatTotal)),
                " ticks=",
                vm.toString(lentFrom0Ticks)
            )
        );
        assertEq(
            uint256(pair.ledger0().lentCollatTotal),
            lentFrom1Ticks,
            string.concat(
                "token0 lentCollatTotal != sum over token1 loan ticks of lentCollateral: pool=",
                vm.toString(uint256(pair.ledger0().lentCollatTotal)),
                " ticks=",
                vm.toString(lentFrom1Ticks)
            )
        );
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 96
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_7_lentCollateralSplitsSharesPriceAndWedge() public view {
        uint256 n = handler.loanCount();
        uint256[2] memory nonLentCustody;
        uint256[2] memory lentPrincipal;
        for (uint256 i; i < n; ++i) {
            LoanInfo memory ln = _v().getLoan(handler.loanAt(i));
            if (ln.owner == address(0) || ln.amount == 0) continue;
            if (_v().getTickVersion(ln.tick, ln.isToken0) != uint232(ln.tickVersion)) continue;
            uint256 side = ln.isToken0 ? 1 : 0;
            if (!ln.isLent) {
                assertEq(ln.collateralWedge, 0, "a non-lent loan carries a wedge");
                assertEq(ln.collateralShares, 0, "a non-lent loan owns shares");
                nonLentCustody[side] += ln.collateral;
                continue;
            }
            assertGt(ln.collateralShares, 0, "a live lent loan owns no share");
            assertLe(ln.collateralWedge, ln.collateral, "the wedge exceeds the custody");
            assertGe(
                ln.collateral - ln.collateralWedge,
                ln.collateralShares,
                "a lent principal is under the price its shares cost at any index from RAY"
            );
            nonLentCustody[side] += ln.collateralWedge;
            lentPrincipal[side] += ln.collateral - ln.collateralWedge;
        }
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertEq(l0.lentCollatTotal, lentPrincipal[0], "token0 lentCollatTotal != the lent loans' booked prices");
        assertEq(l1.lentCollatTotal, lentPrincipal[1], "token1 lentCollatTotal != the lent loans' booked prices");
        assertEq(
            uint256(l0.collateralBalance) - l0.lentCollatTotal,
            nonLentCustody[0],
            "token0 non-lent floor != non-lent collateral plus every wedge"
        );
        assertEq(
            uint256(l1.collateralBalance) - l1.lentCollatTotal,
            nonLentCustody[1],
            "token1 non-lent floor != non-lent collateral plus every wedge"
        );
    }

    /// @dev Loans on the book whose recorded tick version no longer matches the live one: the ONLY direct evidence
    /// that a cascade actually COMMITTED. `liquidate()`'s own return cannot carry it, because every entry point
    /// runs `liquidateUntilStable` inline — the price shock that puts a loan under water settles it in its own
    /// preamble, and the explicit `liquidate()` that follows correctly finds nothing left to do.
    function _liquidatedLoansOnTheBook() internal view returns (uint256 count_) {
        uint256 n = handler.loanCount();
        for (uint256 i; i < n; ++i) {
            LoanInfo memory ln = _v().getLoan(handler.loanAt(i));
            if (ln.owner == address(0)) continue;
            if (_v().getTickVersion(ln.tick, ln.isToken0) != uint232(ln.tickVersion)) count_++;
        }
    }

    function _slotSeenBefore(LoanInfo[] memory book, bool[] memory live, uint256 i) private pure returns (bool) {
        for (uint256 j; j < i; ++j) {
            if (live[j] && _sameSlot(book[j], book[i])) return true;
        }
        return false;
    }

    function _assertSlotDebt(
        TickData memory td,
        LoanInfo[] memory book,
        bool[] memory live,
        uint256 i,
        string memory at
    ) private pure {
        uint256 count;
        uint256 principal;
        uint256 scaledDebt;
        for (uint256 j; j < book.length; ++j) {
            if (!live[j] || !_sameSlot(book[j], book[i])) continue;
            count++;
            principal += book[j].amount;
            scaledDebt += book[j].scaledDebt;
        }
        assertEq(td.loans, count, string.concat("tickData.loans != the loans resting in it @", at));
        assertEq(td.amount, principal, string.concat("tickData.amount != sum of the loans' principal @", at));
        assertEq(td.scaledDebt, scaledDebt, string.concat("tickData.scaledDebt != sum of the loans' slices @", at));
    }

    function _slotTotals(LoanInfo[] memory book, bool[] memory live, uint256 i)
        private
        pure
        returns (uint256 collateral_, uint256 lent_, uint256 shares_)
    {
        for (uint256 j; j < book.length; ++j) {
            if (!live[j] || !_sameSlot(book[j], book[i])) continue;
            collateral_ += book[j].collateral;
            if (!book[j].isLent) continue;
            lent_ += book[j].collateral - book[j].collateralWedge;
            shares_ += book[j].collateralShares;
        }
    }

    function _sameSlot(LoanInfo memory a, LoanInfo memory b) private pure returns (bool) {
        return a.isToken0 == b.isToken0 && a.tick == b.tick && a.tickVersion == b.tickVersion;
    }

    function _slotLabel(LoanInfo memory a) private pure returns (string memory) {
        return string.concat(
            a.isToken0 ? "token0 tick " : "token1 tick ", vm.toString(a.tick), " v", vm.toString(uint256(a.tickVersion))
        );
    }

    /* ══════════════════ the run's coverage table
    ══════════════════ */

    /// @notice The run's coverage table. A driver that silently stops reaching `liquidate`, or never builds a wedged
    /// lent close, passes every invariant above VACUOUSLY, so the table is printed unconditionally and read.
    /// @dev No floor is asserted per run: Foundry samples the selector list uniformly per call and resets handler
    /// storage between runs, so any per-run floor fails on luck in a long enough campaign (a 100,000-run campaign
    /// found runs that landed 6 actions and shrunk replays that admitted none), and the shrunk sequence is persisted
    /// and replayed, so the failure sticks on a clean tree. The floors are hard-asserted in
    /// {test_coverage_everyActionClassFiresOnADeterministicWalk}, which drives every action class on purpose and
    /// cannot flake; a class stuck at zero across the table's runs is the signal.
    function afterInvariant() external view {
        console2.log("=== campaign harness coverage (this run) ===");
        console2.log("  borrow                :", handler.numBorrow());
        console2.log("  lendCollateral (borrow):", handler.numLendCollat());
        console2.log("  lendCollateral (opt-in):", handler.numLendCollatOptIn());
        console2.log("  lendCollateral refused :", handler.numLendCollatOptInRefused() + handler.numLendCollatRefused());
        console2.log("  unlendCollateral      :", handler.numUnlendCollat());
        console2.log("  repay (partial)       :", handler.numRepayPartial());
        console2.log("  repay (full)          :", handler.numRepayFull());
        console2.log("  repay (full, re-homed):", handler.numRepayFullRehomed());
        console2.log("  WEDGED full lent close:", handler.numWedgedLentClose());
        console2.log("  lend                  :", handler.numLend());
        console2.log("  unlend                :", handler.numUnlend());
        console2.log("  placeOrder            :", handler.numPlace());
        console2.log("  cancelOrder           :", handler.numCancel());
        console2.log("  collectOrder          :", handler.numCollect());
        console2.log("  fillTick              :", handler.numFill());
        console2.log("  swap (incl. shocks)   :", handler.numSwap());
        console2.log("  swapWithHint          :", handler.numSwapHinted());
        console2.log("  price shocks          :", handler.numPriceShock());
        console2.log("  mint                  :", handler.numMint());
        console2.log("  burn                  :", handler.numBurn());
        console2.log("  flash                 :", handler.numFlash());
        console2.log("  flash refused         :", handler.numFlashRefused());
        console2.log("  skims / nonzero       :", handler.numSkim(), handler.numSkimNonZero());
        console2.log("  skims refused         :", handler.numSkimRefused());
        console2.log("  liquidate calls       :", handler.numLiquidate());
        console2.log("  liquidated TICKS      :", handler.numLiquidationTicks());
        console2.log("  equivalence probes    :", handler.numEquivProbes());
        console2.log("  equivalence gated     :", handler.numEquivGated());
        console2.log("  equivalence re-homed  :", handler.numEquivRehomed());
        console2.log("  moveLoanTick          :", handler.numMoveLoanTick());
        console2.log("  moveLoanTick (lent)   :", handler.numMoveLentLoanBatched());
        console2.log("  moveLoanTick refused  :", handler.numMoveLoanTickRefused());
        console2.log("  states with front > 0 :", handler.numFrontObserved());
        console2.log("  max fronted0 / fronted1:", handler.maxFront0(), handler.maxFront1());
        console2.log("  max util0 / util1 (bps):", handler.maxUtil0Bps(), handler.maxUtil1Bps());
        console2.log("  max re-home cut (wei)  :", handler.maxRehomeCut());
        console2.log("  loans on the book     :", handler.loanCount());
        console2.log("  loans the cascade COMMITTED on:", _liquidatedLoansOnTheBook());
    }

    function _raw(bool isToken0, uint256 amount18) internal view returns (uint256 amount_) {
        amount_ = FixedPointMathLib.max(amount18 / 10 ** (18 - (isToken0 ? token0 : token1).decimals()), 1);
    }

    function _tickAboveSpot(bool isToken0, int24 offset) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        (,,,, uint64 precision0, uint64 precision1) = _v().getCurveParams();
        (r0, r1) = (r0 * precision0, r1 * precision1);
        tick_ = _v()
            .calcTickAtPrice(
                isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1,
                isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1(),
                _v().previewYieldAccumulator(isToken0),
                true
            ) + _v().getTickBuffer() + offset;
    }

    function _borrowAboveSpot(address who, bool isToken0, uint128 amount, int24 offset, bool collateralLent)
        internal
        returns (LoanId id_)
    {
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: amount, liquidationTick: _tickAboveSpot(isToken0, offset), maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(who, _raw(!isToken0, 5_000_000e18));
        vm.startPrank(who);
        collateral.approve(address(pair), type(uint256).max);
        (id_,) = pair.borrowTracked(bp);
        if (collateralLent) pair.lendCollateral(id_);
        vm.stopPrank();
    }

    function _repayInFull(LoanId id, address who) internal {
        LoanInfo memory loan = _v().getLoan(id);
        uint256 m = loan.isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1();
        MockERC20 debt = loan.isToken0 ? token0 : token1;
        debt.mint(who, Repay._calcAmountToRepay(loan.scaledDebt, m) + _raw(loan.isToken0, 1e18));
        vm.startPrank(who);
        debt.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _growIndex(bool isToken0, uint256 borrow18, uint256 warpSecs, uint32 baseRateBps) internal {
        pair.updateState();
        uint256 before = isToken0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex;
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: baseRateBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
        LoanId id = _borrowAboveSpot(
            indexer, isToken0, uint128(_raw(isToken0, borrow18)), isToken0 ? int24(3) : int24(400), false
        );
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();
        _repayInFull(id, indexer);
        pair.updateState();
        assertGt(
            isToken0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex,
            before,
            "accrual helper: the supply index did not move"
        );
    }

    function _rawForTheWallAt(uint256 idxSeed, uint256 amount18) internal view returns (uint256 amount_) {
        uint256 n = handler.orderCount();
        if (n == 0) return amount18;
        amount_ = _raw(!_v().getOrder(handler.orderAt(_bound(idxSeed, 0, n - 1))).inputIsToken0, amount18);
    }

    function _rawForTheLoanAt(uint256 idxSeed, uint256 amount18) internal view returns (uint256 amount_) {
        uint256 n = handler.loanCount();
        if (n == 0) return amount18;
        amount_ = _raw(_v().getLoan(handler.loanAt(_bound(idxSeed, 0, n - 1))).isToken0, amount18);
    }

    function _lpPayingAUnitOfEachSide(uint256 lpAmount) internal view returns (uint256 lp_) {
        uint256 supply = lpOf(address(pair)).totalSupply();
        (uint256 r0, uint256 r1) = _v().getReserves();
        lp_ = FixedPointMathLib.max(lpAmount, 2 * FixedPointMathLib.max(supply.divUp(r0), supply.divUp(r1)));
    }

    function _shockLands(uint256 amount) internal returns (bool lands_) {
        uint256 snap = vm.snapshotState();
        uint256 before = handler.numPriceShock();
        handler.h_priceShock(amount, true);
        lands_ = handler.numPriceShock() > before;
        vm.revertToStateAndDelete(snap);
    }

    function _largestShockTheBandAdmits() internal returns (uint256 amount_) {
        uint256 lo = _raw(false, 20_000e18);
        uint256 hi = _raw(false, 900_000e18);
        if (_shockLands(hi)) return hi;
        if (!_shockLands(lo)) return lo;
        while (hi - lo > lo / 64) {
            uint256 mid = (lo + hi) / 2;
            if (_shockLands(mid)) lo = mid;
            else hi = mid;
        }
        amount_ = lo;
    }

    function _priceShockInOneBlock(uint256 seed) internal {
        handler.h_priceShock(_spreadGuardOff() ? seed : _largestShockTheBandAdmits(), true);
    }

    function _priceShockAcrossBlocks(uint256 amount) internal {
        if (_spreadGuardOff()) {
            handler.h_priceShock(amount, true);
            return;
        }
        uint256 floor = _raw(false, 20_000e18);
        for (uint256 b; b < 256 && amount >= floor; ++b) {
            uint256 snap = vm.snapshotState();
            if (b != 0) {
                vm.warp(vm.getBlockTimestamp() + 2 * uint256(_v().getPriceDecay()) + 1);
                pair.updateState();
            }
            uint256 step = FixedPointMathLib.min(_largestShockTheBandAdmits(), amount);
            if (!_shockLands(step)) {
                vm.revertToStateAndDelete(snap);
                break;
            }
            handler.h_priceShock(step, true);
            amount -= step;
        }
    }

    /// @dev A loan whose COLLATERAL side carries a seasoned `L`, opted in and closed IN THE SAME BLOCK. Retried
    /// across sizes because a collateral less than one raw unit above its shares' price leaves no wedge; a miss is
    /// rolled back, so the walk's loan indices start from the one wedged close whatever the number of tries.
    function _buildAndCloseAWedgedLentLoan() internal {
        for (uint256 k; k < 256 && handler.numWedgedLentClose() == 0; ++k) {
            uint256 snap = vm.snapshotState();
            handler.h_optInAndCloseInOneBlock(uint256(keccak256(abi.encode("wedge", k))), 3 + k, true);
            if (handler.numWedgedLentClose() == 0) vm.revertToStateAndDelete(snap);
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_coverage_everyActionClassFiresOnADeterministicWalk() public virtual {
        _growIndex(true, 100_000e18, 365 days, 20_000);
        _growIndex(false, 10_000e18, 365 days, 20_000);
        _growIndex(true, 100_000e18, 365 days, 20_000);
        _checkIdentity("seasoned genesis");

        _buildAndCloseAWedgedLentLoan();
        _checkIdentity("deterministic walk / wedged close");

        for (uint256 i; i < 8; ++i) {
            handler.h_lend(i % 2 == 0, _raw(i % 2 == 0, 50e18 + i * 7e18));
            handler.h_borrow(uint256(keccak256(abi.encode("amt", i))), i, i % 2 == 0, true);
            handler.h_lendCollateral(i);
            // the maker's INPUT side decides which side of spot the tick may rest on, so both are driven
            handler.h_placeOrder(true, i, _raw(true, 30e18 + i * 3e18), i % 2 == 1);
            handler.h_placeOrder(false, i + 10, _raw(false, 30e18 + i * 3e18), i % 2 == 0);
            _checkIdentity("deterministic walk / admissions");
        }
        handler.h_borrowLadderBounded(uint256(keccak256("ladder")), false, true);
        for (uint256 i; i < 12; ++i) {
            handler.h_moveLoanTick(i, i % 2 == 0 ? int256(3 + i) : -int256(2 + i / 2));
            _checkIdentity("deterministic walk / moves");
        }
        handler.h_flash(_raw(true, 123e18), true);
        handler.h_flash(_raw(false, 77e18), false);
        for (uint256 i; i < 12; ++i) {
            handler.h_fillTick(i, _raw(i % 2 != 0, 20e18), i % 2 == 0);
            handler.h_fillTickAtRestingWall(i, _rawForTheWallAt(i, 20e18));
            handler.h_swap(_raw(i % 2 != 0, 30e18 + i * 5e18), i % 2 == 0);
            handler.h_swapWithHint(_raw(i % 2 == 0, 40e18 + i * 5e18), i % 2 != 0, i * 257);
        }
        for (uint256 i; i < 6; ++i) {
            handler.h_collectOrderResolved(i);
        }
        // fresh walls: the wall-aware fills above consume the ones placed at admission, and a cancel needs
        // something still resting
        handler.h_placeOrder(true, 4, _raw(true, 25e18), true);
        handler.h_placeOrder(false, 14, _raw(false, 25e18), false);
        handler.h_cancelOrderResolved(handler.orderCount() - 1);
        handler.h_cancelOrderResolved(handler.orderCount() - 2);
        handler.h_mint(_raw(true, 40e18));
        handler.h_burn(_lpPayingAUnitOfEachSide(3_000_000_000));
        handler.h_warp(30 days);
        handler.h_repayPartial(2, _rawForTheLoanAt(2, 12_345));
        handler.h_repayPartial(0, _rawForTheLoanAt(0, 999_999));
        _checkIdentity("deterministic walk / mid");

        // the OPT-OUT exit first: a full close deletes the loan, so a driver that repays before it opts out never
        // exercises `unlendCollateral` at all
        for (uint256 i; i < 10; ++i) {
            handler.h_lentCollateralExitsAgree(i);
            handler.h_unlend(i % 2 == 0, _raw(i % 2 == 0, 5e18));
            if (i % 3 == 0) handler.h_unlendCollateral(i);
            _checkIdentity("deterministic walk / opt-outs");
        }
        for (uint256 i; i < 10; ++i) {
            handler.h_repayFull(i);
            _checkIdentity("deterministic walk / full closes");
        }

        // fresh, TIGHT-margin loans that are still open when the shock lands: the cascade has nothing to commit
        // against a book the exits above already emptied. The shocks all push the SAME way — an oscillating price
        // walks back to where it started and liquidates nobody.
        for (uint256 i; i < 6; ++i) {
            handler.h_borrow(uint256(keccak256(abi.encode("victim", i))), 1, true, i % 2 == 1);
        }
        for (uint256 i; i < 8; ++i) {
            _priceShockInOneBlock(uint256(keccak256(abi.encode("shock", i))));
            handler.h_warp(120 days);
            handler.h_liquidateDeep(200);
            _checkIdentity("deterministic walk / cascade");
        }

        console2.log("=== deterministic walk coverage ===");
        console2.log(
            "  borrow / lendCollateral / opt-in:",
            handler.numBorrow(),
            handler.numLendCollat(),
            handler.numLendCollatOptIn()
        );
        console2.log(
            "  repay partial / full / wedged   :",
            handler.numRepayPartial(),
            handler.numRepayFull(),
            handler.numWedgedLentClose()
        );
        console2.log(
            "  lend / unlend / unlendCollateral:", handler.numLend(), handler.numUnlend(), handler.numUnlendCollat()
        );
        console2.log(
            "  place / cancel / collect / fill  :", handler.numPlace(), handler.numCancel(), handler.numCollect()
        );
        console2.log(
            "  fillTick / swap / shocks         :", handler.numFill(), handler.numSwap(), handler.numPriceShock()
        );
        console2.log("  mint / burn / flash              :", handler.numMint(), handler.numBurn(), handler.numFlash());
        console2.log("  liquidate calls / TICKS          :", handler.numLiquidate(), handler.numLiquidationTicks());
        console2.log("  loans the cascade COMMITTED on   :", _liquidatedLoansOnTheBook());
        console2.log(
            "  equiv probes / gated / re-homed  :",
            handler.numEquivProbes(),
            handler.numEquivGated(),
            handler.numEquivRehomed()
        );
        console2.log("  full repays BLOCKED (must be 0)  :", handler.fullRepayBlocked());
        console2.log("  equiv MISMATCHES  (must be 0)    :", handler.equivMismatches());

        assertGt(handler.numBorrow(), 0, "COVERAGE: borrow");
        assertGt(handler.numLendCollat() + handler.numLendCollatOptIn(), 0, "COVERAGE: lendCollateral");
        assertGt(handler.numUnlendCollat(), 0, "COVERAGE: unlendCollateral");
        assertGt(handler.numRepayPartial(), 0, "COVERAGE: partial repay");
        assertGt(handler.numRepayFull(), 0, "COVERAGE: full repay");
        assertGt(handler.numWedgedLentClose(), 0, "COVERAGE: no WEDGED full lent close was ever built");
        assertGt(handler.numLend(), 0, "COVERAGE: lend");
        assertGt(handler.numUnlend(), 0, "COVERAGE: unlend");
        assertGt(handler.numPlace(), 0, "COVERAGE: placeOrder");
        assertGt(handler.numCancel(), 0, "COVERAGE: cancelOrder");
        assertGt(handler.numCollect(), 0, "COVERAGE: collectOrder");
        assertGt(handler.numFill(), 0, "COVERAGE: fillTick");
        assertGt(handler.numSwap(), 0, "COVERAGE: swap");
        assertGt(handler.numSwapHinted(), 0, "COVERAGE: swapWithHint");
        assertGt(handler.numMint(), 0, "COVERAGE: mint");
        assertGt(handler.numBurn(), 0, "COVERAGE: burn");
        assertGt(handler.numFlash(), 0, "COVERAGE: flashLoan");
        assertGt(handler.numLiquidate(), 0, "COVERAGE: liquidate");
        assertGt(handler.numMoveLoanTick(), 0, "COVERAGE: moveLoanTick");
        assertGt(handler.numMoveLentLoanBatched(), 0, "COVERAGE: a lent loan moved through unlend, move, lend");
        assertGt(_liquidatedLoansOnTheBook(), 0, "COVERAGE: no cascade ever COMMITTED against a loan on the book");
        assertGt(
            handler.numEquivProbes(), 0, "COVERAGE: the lent-collateral equivalence probe never compared two live exits"
        );
        assertEq(handler.fullRepayBlocked(), 0, "a full repay was blocked on the deterministic walk");
        assertEq(handler.equivMismatches(), 0, "the two lent-collateral exits disagreed on the deterministic walk");

        handler.skimNow(true, 0);
        handler.skimNow(false, 0);
        handler.skimNow(true, 3);
        handler.skimNow(false, 3);
        assertGt(handler.numSkimNonZero(), 0, "COVERAGE: no skim took a nonzero surplus");
        assertEq(handler.skimBreaches(), 0, string(abi.encodePacked(handler.skimBreachTag())));
        _checkIdentity("deterministic walk after the skims");
        assertGt(handler.numListedRefusals(), 0, "COVERAGE: the walk met no designed refusal");
        _assertNoUnlistedRefusal("deterministic walk");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_everyRefusalIsOnItsDoorsListAndEveryCampaignIdentityHolds() public virtual {
        _campaignWalk(41, 96);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_secondSeed_everyRefusalIsOnItsDoorsListAndEveryCampaignIdentityHolds() public virtual {
        _campaignWalk(42, 96);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_moveLoan_refusedWhereTheSideIsPastItsCap_isARefusalItsDoorNames() public virtual {
        handler.h_borrow(
            795_510_907_089_783_628_440_106_875_482_591_595_973,
            20_422_641_706_217_462_057_774_622_062_087_721,
            false,
            false
        );
        handler.h_borrowLadderBounded(2_000_000_000_000_000, false, false);
        handler.h_priceShock(60_000_000_000_000_000_000, false);
        handler.h_borrowLadderBounded(type(uint256).max - 1, false, true);
        handler.h_priceShock(150_366_252_978_583_445_101_846_031_076_488_020_330_042, false);
        handler.h_moveLoanTick(
            1_537_097_697_376_406_634_249_177_243_411_133_916_593_373_246_296_656_249_917_712,
            -8_116_747_987_196_740_922_658_234_411_869_960_106_108_605_336_539_074_380_932_488
        );
        assertEq(handler.numMoveLoanTickRefused(), 1, "the move was not refused");
        assertEq(
            handler.refusalsSeen(
                handler.h_moveLoanTick.selector, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector
            )
            + handler.refusalsSeen(
                bytes4(keccak256("lentLoanMoveBatch()")), IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector
            ),
            1,
            "the move was not refused over the side's cap"
        );
        _assertNoUnlistedRefusal("a move onto a side past its cap");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_refusedWhereItsInterestCannotBeFronted_isARefusalItsDoorNames() public virtual {
        handler.h_borrow(
            1_048_575,
            7_429_095_172_697_500_328_088_003_440_488_516_174_471_321_679_425_139_257_651_076_286_976_140_745_577,
            true,
            true
        );
        handler.h_mint(39_241_853_024_487_472_524_191_387_844_614);
        handler.h_mint(2_529_224_809_568_559_976_284_038_377_170_348_410_616_923_581_634_933_982);
        handler.h_repayPartial(446_003_732_976_631, 40_118_890_947_846_816_570_170_246_307_014_832_674_517_849);
        handler.h_swap(22_910, false);
        handler.h_swapWithHint(
            3234, true, 8_336_726_402_141_133_263_836_857_813_097_149_814_858_142_395_979_734_776_457_133
        );
        handler.h_swap(9676, true);
        handler.h_borrowLadderBounded(11_724_814_666_137_251_898_618_775_879_722_185_785_381, true, true);
        handler.h_warp(1_000_000_000_000_000_000_000_000);
        handler.h_swapWithHint(3128, false, 2624);
        handler.h_moveLoanTick(
            6_354_357_363_611_486_792_224_360_222_092_095_912_607_980_157_215_425_811_036_257_399_024,
            -2_596_044_146_271_256_955_682_900_635_088_235_787_548_160_052_023_458_972
        );
        handler.h_mint(3600);
        handler.h_borrowLadderBounded(
            100_017_244_046_696_189_715_241_174_788_797_299_328_839_466_986_446_414_069_034_602_201_743_829_479_782,
            true,
            false
        );
        handler.h_warp(396);
        handler.h_burn(15_008_578_630_118_731_682_731_905_355_846_834_104_230_626_138_523_737);
        assertEq(
            handler.refusalsSeen(
                LenderProtectionHandler.h_burn.selector, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
            ),
            1,
            "the burn was not refused over the interest the side cannot front"
        );
        _assertNoUnlistedRefusal("a burn whose interest cannot be fronted");
    }

    function _campaignWalk(uint256 seed, uint256 calls) internal {
        bytes4[] memory doors = _selectors();
        for (uint256 i; i < calls; ++i) {
            uint256 word = uint256(keccak256(abi.encode(seed, i)));
            (bool ok, bytes memory err) = address(handler).call(_campaignCall(doors[word % doors.length], word));
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(err, 0x20), mload(err))
                }
            }
            if (i % 16 == 15) _checkIdentity("seeded campaign walk");
        }
        _checkIdentity("seeded campaign walk");
        invariant_6_perTickAggregatesTrackPoolWideTwins();
        invariant_7_lentCollateralSplitsSharesPriceAndWedge();
        assertEq(handler.fullRepayBlocked(), 0, "a full repay was blocked on the seeded walk");
        assertEq(handler.equivMismatches(), 0, "the two lent-collateral exits disagreed on the seeded walk");
        assertEq(handler.skimBreaches(), 0, string(abi.encodePacked(handler.skimBreachTag())));
        assertGt(handler.numBorrow() + handler.numPlace() + handler.numSwap(), 0, "the seeded walk landed nothing");
        _assertNoUnlistedRefusal("seeded campaign walk");
    }

    function _campaignCall(bytes4 door, uint256 word) internal pure returns (bytes memory data_) {
        bytes memory kinds = _campaignArguments(door);
        data_ = abi.encodePacked(door);
        for (uint256 k; k < kinds.length; ++k) {
            uint256 argument = uint256(keccak256(abi.encode(word, k)));
            if (kinds[k] == "b") argument &= 1;
            data_ = abi.encodePacked(data_, argument);
        }
    }

    function _campaignArguments(bytes4 door) internal pure returns (bytes memory kinds_) {
        if (door == LenderProtectionHandler.h_borrow.selector) return "uubb";
        if (door == UniPoolPairCampaignHandler.h_borrowLadderBounded.selector) return "ubb";
        if (door == UniPoolPairCampaignHandler.h_optInAndCloseInOneBlock.selector) return "uub";
        if (door == LenderProtectionHandler.h_lend.selector) return "bu";
        if (door == LenderProtectionHandler.h_unlend.selector) return "bu";
        if (door == LenderProtectionHandler.h_placeOrder.selector) return "buub";
        if (door == LenderProtectionHandler.h_swap.selector) return "ub";
        if (door == UniPoolPairCampaignHandler.h_priceShock.selector) return "ub";
        if (door == UniPoolPairCampaignHandler.h_flash.selector) return "ub";
        if (door == UniPoolPairCampaignHandler.h_skimSurplus.selector) return "bu";
        if (door == LenderProtectionHandler.h_fillTick.selector) return "uub";
        if (door == LenderProtectionHandler.h_swapWithHint.selector) return "ubu";
        if (door == UniPoolPairCampaignHandler.h_repayPartial.selector) return "uu";
        if (door == UniPoolPairCampaignHandler.h_fillTickAtRestingWall.selector) return "uu";
        if (door == UniPoolPairCampaignHandler.h_moveLoanTick.selector) return "uu";
        kinds_ = "u";
    }

    /* ══════════════════ 2. whole-cycle conservation on every LENT exit
    ══════════════════ */

    /// @notice Randomized LENT lifecycles on the token0 side, metered whole-cycle with the index grown BETWEEN
    /// admission and exit by REAL accrual, asserting the rule every lent exit obeys: the pool never pays out more
    /// than the shares it retired were worth.
    /// @dev The metered set is exactly the lent admissions and lent exits. Swap, mint, burn, flash and liquidation
    /// move raw across the sides with no share counterpart on the metered side, so they are NOT measured — they run
    /// between a {_meterClose} and the next {_meterMark}, which is what that escape hatch is for. Including them
    /// would not make the meter stricter, it would make it meaningless.
    /// @dev The lent-collateral cycle borrows TOKEN1 against TOKEN0 collateral, so the collateral side is the side
    /// whose `L` {_growIndex} seasons; the tick offset is deliberately far from spot so the noise phase
    /// cannot liquidate the position out from under the open window.
    /// @notice The lent-exit capacity quote on a replayed lent campaign stays within dust of the exit the door
    /// accepts, and the exact sizer ({IUniPoolPairViews.getMaxUnlendShares}) is probed against the live door on
    /// every exit. The quote prices the {IUniPoolPairCore.UniPoolPairLentCapacityExceeded} gate while an exit can
    /// also be refused by the front admission ({IUniPoolPairCore.UniPoolPairInsufficientLiquidity}), so it is not an
    /// attainable size in general; the sizer's strictly-inside regimes are pinned by the directed suites
    /// (`UniPoolPairMaxUnlendShares`, `UniPoolPairMaxUnlendAssets`). {_checkIdentity} is green through the replay.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getLentExitCapacity_quoteStaysWithinDustOfTheAcceptedExit() public virtual {
        _runLentCycles(55_214_075_675_240_039_532_349_544_984_008_970_003_665_857_501_600_421_830_527_181_960_249_344);
        console2.log("getLentExitCapacity quote MINUS what unlend accepted (wei)", shortfallAgainstQuote);
        console2.log("exact sizer probes / bound strictly inside", exactSizerProbes, exactSizerBoundBelowFull);
        assertLe(
            shortfallAgainstQuote, 64, "the quote/execution gap grew past dust: this is no longer a rounding boundary"
        );
        assertGt(exactSizerProbes, 0, "the exact sizer was never probed against the live door on the replay");
        _logRefusalTally("lent campaign replay");
    }

    function _squeezeTheSideCapOntoItsDebt(bool isToken0) internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        uint16 lo;
        uint16 hi = _v().getBorrowLimitBps();
        while (hi - lo > 1) {
            uint16 mid = lo + (hi - lo) / 2;
            factory.setBorrowLimitBps(mid, ps);
            if (pair.committedSideCap(isToken0) >= gross) hi = mid;
            else lo = mid;
        }
        factory.setBorrowLimitBps(hi, ps);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_twoBucketCap_aRehomedLentCancelPastTheCapMovesTheCapByItsRoundingCutOnly() public virtual {
        handler.h_borrow(_raw(true, 118_894_593_396_885_314_493), 8257, true, false);
        handler.h_placeOrder(true, 3, _raw(true, 73_129_465_878_239_998_999), true);
        handler.h_placeOrder(
            true,
            2_529_224_809_568_559_976_284_038_377_170_348_410_616_923_581_634_933_982,
            _raw(true, 199_999_002_731_225_363_696),
            true
        );
        handler.h_borrowLadderBounded(_raw(true, 1_700_156_921_028_351_650_058_686), true, false);
        handler.h_repayFull(17_555);
        _squeezeTheSideCapOntoItsDebt(true);
        _priceShockAcrossBlocks(_raw(false, 880_038_254_819_327_482_335_096));
        handler.h_cancelOrderResolved(3_688_879_454_113_936_056);
        (, uint128 sharesBefore,) = _v().getSupplyPosition(address(handler), true);
        handler.h_cancelOrderResolved(
            23_475_836_982_223_459_666_506_826_196_497_407_967_971_053_825_512_673_467_653_349
        );
        (, uint128 sharesAfter,) = _v().getSupplyPosition(address(handler), true);
        (uint256 excess0,) = handler.excessNow();

        assertGt(sharesAfter, sharesBefore, "COVERAGE: the lent cancel re-homed onto the maker's supply position");
        assertGt(excess0, handler.excess0Mid(), "COVERAGE: the re-home moved a token0 side already past its cap");
        assertGt(handler.rehomeCut0(), 0, "the credit's rounding cut stayed in the pair");
        assertLe(excess0 - handler.excess0Mid(), handler.rehomeCut0(), "the cap moved by no more than that cut");
        invariant_5_twoBucketCapHeldOrCapacityReturned();
    }

    /// forge-config: default.fuzz.runs = 96
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_2_lentCycleNeverPaysPastTheRetiredShares(uint256 seed) public virtual {
        _runLentCycles(seed);
    }

    function _runLentCycles(uint256 seed) internal {
        _growIndex(true, 100_000e18, 365 days, 20_000);
        assertGt(pair.ledger0().supplyIndex, RAY, "setup: the token0 index is seasoned, so the admission floor bites");

        ValueMeter memory m = _meterOpen(true);
        uint256 rnd = seed;

        for (uint256 cycle; cycle < 4; ++cycle) {
            rnd = uint256(keccak256(abi.encode(rnd, cycle)));
            uint256 kind = rnd % 3;

            if (kind == 0) _cycleLendUnlend(m, rnd);
            else if (kind == 1) _cycleLentOrder(m, rnd);
            else _cycleLentCollateral(m, rnd);

            _checkIdentity("lent cycle");
        }

        console2.log("cycles that CLOSED", closedCycles);
        console2.log("worst getLentExitCapacity quote vs what unlend accepted (wei)", shortfallAgainstQuote);
        console2.log("exits the lent-exit capacity gate refused", gatedExits);
        _logRefusalTally("campaign lent cycles");
        assertGe(closedCycles, 2, "fewer than half the metered cycles closed: this run measured almost nothing");
        _assertMeterSound(m, 8, closedCycles, "campaign lent cycles (token0)");
        _assertWedgeBoth();
    }

    function _cycleLendUnlend(ValueMeter memory m, uint256 rnd) internal {
        _meterMark(m);
        uint128 offer = uint128(_raw(true, 20_000e18 + (rnd % 40_000e18) + 7));
        token0.mint(lender, offer);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        (, uint128 booked) = pair.lendAssets(true, offer, address(0));
        vm.stopPrank();
        _meterClose(m, "lend");

        _noise(rnd);

        _meterMark(m);
        (uint128 raw,,) = _v().getSupplyPosition(lender, true);
        uint128 want = rnd % 2 == 0 ? raw : uint128(1 + (uint256(booked) / 3));
        if (want > raw) want = raw;
        // a LENT exit is capacity-gated by design, and the interface says to read the size the side can deliver
        // before asking for it ({IUniPoolPairViews.getLentExitCapacity}); clamping to that is using production's
        // own answer, not working around a refusal
        uint256 exitCap = _v().getLentExitCapacity(true);
        if (want > exitCap) want = uint128(exitCap);
        _assertMaxUnlendSharesIsExact();
        if (want == 0) {
            _meterClose(m, "unlend (the side could deliver nothing)");
            gatedExits++;
            return;
        }
        uint128 accepted = _unlendTheLargestThatFits(want);
        Window memory w = _meterClose(m, "unlend");
        if (accepted == 0) {
            gatedExits++;
            return;
        }
        assertGt(w.sharesBurned, 0, "the metered unlend retired no share: the cycle is not closed");
        closedCycles++;
        // the EXIT window on its own, not just the cycle total: a supply exit is fully share-backed, so nothing
        // legitimately lets it pay past the burn's own worth, and the total would hide it behind the admission
        assertGe(w.delta, 0, "EXIT unlend paid more than the shares it retired were worth");
    }

    function _assertMaxUnlendSharesIsExact() internal {
        uint256 outer = vm.snapshotState();
        pair.updateState();
        address(pair).call(abi.encodeWithSignature("liquidate(uint256)", uint256(400)));
        pair.updateState();
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        if (held == 0) {
            vm.revertToState(outer);
            return;
        }
        Ledger memory l0 = pair.ledger0();
        uint128 quoted = _v().getMaxUnlendShares(lender, true);
        assertLe(quoted, held, "the exact sizer quoted more shares than the position holds");
        if (quoted < held) {
            uint256 overSnap = vm.snapshotState();
            vm.prank(lender);
            try pair.unlendShares(true, quoted + 1, address(0)) returns (uint256, uint128) {
                assertTrue(false, "unlendShares accepted MORE shares than getMaxUnlendShares quoted");
            } catch (bytes memory err) {
                bytes4 sel = bytes4(err);
                assertTrue(
                    sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                        || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    "the refusal one share past the exact sizer is not a capacity-family revert"
                );
            }
            vm.revertToState(overSnap);
        }
        Arm refusedBy = Arm.NONE;
        if (quoted < held) {
            Arms memory a;
            (refusedBy, a) = _classifyRefusal(
                lender, true, uint256(quoted) + 1, SupplyIndex._toUnderlying(uint256(quoted) + 1, l0.supplyIndex)
            );
            _logArms("campaign lent cycle", refusedBy, a);
        }
        _assertMaxUnlendAssetsIsExact(quoted);
        if (quoted > 0) {
            vm.prank(lender);
            pair.unlendShares(true, quoted, address(0));
            _checkIdentity("the exact sizer's own exit");
        }
        vm.revertToState(outer);
        // counted AFTER the rollback: a counter bumped inside the snapshot is rolled back with it
        if (quoted < held) exactSizerBoundBelowFull++;
        if (quoted > 0) exactSizerProbes++;
        if (quoted < held) _bumpRefusal(refusedBy);
    }

    /// @notice The ASSET door's twin of {_assertMaxUnlendSharesIsExact}: `getMaxUnlendAssets` is admitted, one wei
    /// more is refused, and it never falls below `convertToAssets(getMaxUnlendShares(...))` — the conversion an
    /// ERC-4626 facade would be tempted to ship instead, which is a LOWER bound here and not the answer.
    /// @param shareQuote The share door's quote on the same state.
    function _assertMaxUnlendAssetsIsExact(uint128 shareQuote) internal {
        uint256 index = pair.ledger0().supplyIndex;
        uint128 quoted = _v().getMaxUnlendAssets(lender, true);
        assertGe(
            uint256(quoted),
            SupplyIndex._toUnderlying(shareQuote, index),
            "getMaxUnlendAssets quoted BELOW convertToAssets(getMaxUnlendShares)"
        );
        uint256 overSnap = vm.snapshotState();
        vm.prank(lender);
        try pair.unlendAssets(true, quoted + 1, address(0)) returns (uint128, uint128) {
            assertTrue(false, "unlendAssets accepted MORE than getMaxUnlendAssets quoted");
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "the refusal one wei past the assets sizer is not an exit-gate revert"
            );
        }
        vm.revertToState(overSnap);
        if (quoted == 0) {
            return;
        }
        uint256 exitSnap = vm.snapshotState();
        uint256 balBefore = token0.balanceOf(lender);
        vm.prank(lender);
        pair.unlendAssets(true, quoted, address(0));
        assertEq(token0.balanceOf(lender) - balBefore, quoted, "the sized withdrawal did not pay its exact quote");
        _checkIdentity("the assets sizer's own exit");
        vm.revertToState(exitSnap);
    }

    /// @notice Binary-searches the largest `unlend` the side will actually accept, at or below `want`, and records
    /// how far short of {IUniPoolPairViews.getLentExitCapacity}'s quote it lands.
    /// @dev MEASURED, not assumed: the quote is documented as the size to read before asking, and asking for
    /// exactly it is refused — `unlend` retires the share claim with a CEIL, so the value that has to leave is
    /// strictly above the raw principal quoted, and the last wei of the quote is not attainable. That is a view /
    /// execution parity gap, not a leak, and the harness prices it ({shortfallAgainstQuote}) instead of hiding it
    /// behind a haircut nobody would be able to justify later.
    /// @notice The share count the old principal-keyed door would have burned for `principal`, so the probe keeps
    /// searching in the currency {IUniPoolPairViews.getLentExitCapacity} quotes in.
    /// @param principal The raw principal the caller wants out.
    /// @return shares_ The shares to name on {IUniPoolPairCore.unlendShares}.
    function _sharesForPrincipal(uint128 principal) internal view returns (uint128 shares_) {
        (uint128 raw, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        shares_ = principal >= raw ? held : uint128(uint256(principal).fullMulDivUp(held, raw));
    }

    /// @param want The raw principal the cycle wanted to withdraw, already clamped to the live quote.
    /// @return accepted_ The largest amount the side accepted (0 if it would take nothing at all).
    function _unlendTheLargestThatFits(uint128 want) internal returns (uint128 accepted_) {
        uint128 lo;
        uint128 hi = want;
        while (lo < hi) {
            uint128 mid = lo + (hi - lo + 1) / 2;
            uint256 snap = vm.snapshotState();
            uint128 midShares = _sharesForPrincipal(mid);
            vm.prank(lender);
            try pair.unlendShares(true, midShares, address(0)) {
                lo = mid;
            } catch {
                hi = mid - 1;
            }
            vm.revertToState(snap);
        }
        if (lo == 0) return 0;
        uint128 loShares = _sharesForPrincipal(lo);
        vm.prank(lender);
        pair.unlendShares(true, loShares, address(0));
        accepted_ = lo;
        uint256 shortfall = uint256(want) - lo;
        if (shortfall > shortfallAgainstQuote) shortfallAgainstQuote = shortfall;
    }

    function _cycleLentOrder(ValueMeter memory m, uint256 rnd) internal {
        _meterMark(m);
        // deep out of the money: the noise phase's swaps must not consume this wall, or the exit would burn fewer
        // shares than the admission credited and the cycle would no longer be closed
        int24 tick = _spotTick() - int16(int256(24 + (rnd % 12)));
        uint128 offer = uint128(_raw(true, 15_000e18 + (rnd % 25_000e18) + 3));
        token0.mint(maker, offer);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId, uint128 escrowed) = pair.placeOrderTracked(true, tick, offer, true, address(0));
        vm.stopPrank();
        _meterClose(m, "placeOrder (lent)");
        assertLe(escrowed, offer, "the booked escrow never exceeds the offer");

        _noise(rnd);

        _meterMark(m);
        assertEq(
            _v().getOrder(orderId).owner,
            maker,
            "the metered lent order vanished before its cancel: the cycle would measure nothing"
        );
        vm.prank(maker);
        bool cancelled;
        try pair.cancelOrder(orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            cancelled = true;
        } catch (bytes memory e) {
            // the ONE refusal a lent order's exit is allowed: the side cannot deliver the principal right now.
            // Anything else is a defect and fails HERE, instead of quietly leaving the cycle unmeasured.
            assertEq(
                bytes4(e),
                IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "the metered lent cancel was refused for a reason other than the lent-exit capacity gate"
            );
            gatedExits++;
        }
        Window memory w = _meterClose(m, "cancelOrder (lent)");
        if (!cancelled) return;
        assertGt(w.sharesBurned, 0, "the metered cancel retired no share: the cycle is not closed");
        assertGe(w.delta, 0, "EXIT cancelOrder paid more than the shares it retired were worth");
        closedCycles++;
    }

    function _cycleLentCollateral(ValueMeter memory m, uint256 rnd) internal {
        _meterMark(m);
        LoanId id = _borrowAboveSpot(borrower, false, uint128(_raw(false, 2000e18 + (rnd % 8000e18))), 400, true);
        _meterClose(m, "borrow + lendCollateral (token0 collateral)");

        _noise(rnd);

        _meterMark(m);
        LoanInfo memory ln = _v().getLoan(id);
        assertTrue(
            ln.owner != address(0) && ln.amount != 0, "the metered lent-collateral loan was gone before its close"
        );
        assertEq(ln.owner, borrower, "the metered loan changed hands before its close: the cycle would measure nothing");
        uint256 m1 = _v().getInterestMultiplier1();
        token1.mint(borrower, Repay._calcAmountToRepay(ln.scaledDebt, m1) + _raw(false, 1e18));
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: ln.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        Window memory w = _meterClose(m, "repay (full lent-collateral close)");
        assertGt(w.sharesBurned, 0, "the metered lent-collateral close retired no share: the cycle is not closed");
        closedCycles++;
        assertGe(w.delta, 0, "EXIT lent-collateral close paid past the shares' worth plus the custody it released");
    }

    /// @dev The un-metered phase: real accrual that grows `L` between admission and exit, plus flow that moves the
    /// book without touching the open cycle's shares.
    function _noise(uint256 rnd) internal {
        _growIndex(true, 40_000e18 + (rnd % 60_000e18), 90 days + (rnd % 300 days), 20_000);
        if (rnd % 3 == 0) {
            token1.mint(taker, _raw(false, 30_000e18));
            vm.startPrank(taker);
            token1.approve(address(pair), type(uint256).max);
            try pair.swap(
                SwapParams({
                    amountIn: uint128(_raw(false, 5000e18 + (rnd % 20_000e18))),
                    amountOut: 0,
                    isToken0Out: true,
                    to: taker,
                    callBackData: ""
                })
            ) { }
                catch { }
            vm.stopPrank();
        }
        pair.updateState();
    }

    /// @notice The fill leg, metered on BOTH sides: a lent order placed, FILLED, collected and cancelled inside the
    /// measurement windows, so the fill's share consumption and the collect's reserved payout are both inside the
    /// cycle instead of leaking out of it.
    /// forge-config: default.fuzz.runs = 96
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_2_filledLentOrderCycleNeverPaysPastTheRetiredShares(uint256 seed) public virtual {
        _growIndex(true, 100_000e18, 365 days, 20_000);

        ValueMeter memory mIn = _meterOpen(true);
        ValueMeter memory mOut = _meterOpen(false);

        int24 tick = _spotTick() - int16(int256(2 + (seed % 6)));
        uint128 offer = uint128(_raw(true, 10_000e18 + (seed % 30_000e18) + 5));
        token0.mint(maker, offer);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, offer, true, address(0));
        vm.stopPrank();
        _meterClose(mIn, "placeOrder (lent)");
        _meterClose(mOut, "placeOrder (lent) / output side");

        _growIndex(true, 90_000e18, 200 days, 20_000);
        _meterMark(mIn);
        _meterMark(mOut);

        token1.mint(filler, _raw(false, 200_000e18));
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({
                isToken0Out: true,
                tick: tick,
                amountIn: uint128(_raw(false, 1000e18 + (seed % 8000e18))),
                amountOut: 0,
                to: filler
            })
        ) { }
            catch { }
        vm.stopPrank();
        _meterClose(mIn, "fillTick / maker input side");
        _meterClose(mOut, "fillTick / maker output side");

        _meterMark(mIn);
        _meterMark(mOut);
        vm.prank(maker);
        try pair.collectOrder(orderId, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch { }
        _meterClose(mIn, "collectOrder / maker input side");
        _meterClose(mOut, "collectOrder / maker output side");

        _meterMark(mIn);
        _meterMark(mOut);
        vm.prank(maker);
        try pair.cancelOrder(orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch { }
        _meterClose(mIn, "cancelOrder / maker input side");
        _meterClose(mOut, "cancelOrder / maker output side");

        _checkIdentity("filled lent order cycle");
        _assertMeterSound(mIn, 4, 1, "filled lent order cycle (maker input side)");
        _assertMeterSound(mOut, 4, 0, "filled lent order cycle (maker output side)");
        _assertWedgeBoth();
    }

    address internal filler = address(0xF177);

    function _walkStep(uint256 r) internal {
        _walkOp(r % 12, r);
    }

    function _walkOp(uint256 op, uint256 r) internal {
        uint256 a = r >> 16;
        uint256 b = r >> 96;
        if (op == 0) handler.h_borrow(a, b, r & 1 == 0, r & 2 == 0);
        else if (op == 1) handler.h_lend(r & 1 == 0, a);
        else if (op == 2) handler.h_placeOrder(r & 1 == 0, a, b, r & 2 == 0);
        else if (op == 3) handler.h_swap(a, r & 1 == 0);
        else if (op == 4) handler.h_warp(a);
        else if (op == 5) handler.h_repayFull(a);
        else if (op == 6) handler.skimNow(r & 1 == 0, b);
        else if (op == 7) handler.h_fillTickAtRestingWall(a, b);
        else if (op == 8) handler.h_lendCollateral(a);
        else if (op == 9) handler.h_unlend(r & 1 == 0, a);
        else if (op == 10) handler.h_mint(a);
        else handler.h_cancelOrderResolved(a);
    }

    struct Outcome {
        uint256 actor0;
        uint256 actor1;
        uint256 collector0;
        uint256 collector1;
        uint256 recipient0;
        uint256 recipient1;
        uint256 skimmed0;
        uint256 skimmed1;
    }

    function _differentialRun(uint256 seed, bool withSkims) internal returns (Outcome memory o_) {
        address collector = _v().getFeeCollector();
        address recipient = handler.SKIM_RECIPIENT();
        uint256 c0 = token0.balanceOf(collector);
        uint256 c1 = token1.balanceOf(collector);
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (r % 5 == 0) {
                try pair.liquidate(4096) { } catch { }
                if (!withSkims) continue;
                vm.prank(address(factory));
                try pair.skimSurplus(true, recipient, type(uint256).max) returns (uint256 skimmed) {
                    o_.skimmed0 += skimmed;
                } catch { }
                vm.prank(address(factory));
                try pair.skimSurplus(false, recipient, type(uint256).max) returns (uint256 skimmed) {
                    o_.skimmed1 += skimmed;
                } catch { }
                continue;
            }
            uint256 op = r % 12;
            _walkOp(op == 6 ? 3 : op, r);
        }
        handler.windDown();
        uint256 lpHeld = lpOf(address(pair)).balanceOf(lp);
        if (lpHeld != 0) {
            vm.prank(lp);
            pair.burn(lpHeld, lp);
        }
        o_.actor0 = token0.balanceOf(address(handler)) + token0.balanceOf(lp);
        o_.actor1 = token1.balanceOf(address(handler)) + token1.balanceOf(lp);
        o_.collector0 = token0.balanceOf(collector) - c0;
        o_.collector1 = token1.balanceOf(collector) - c1;
        o_.recipient0 = token0.balanceOf(recipient);
        o_.recipient1 = token1.balanceOf(recipient);
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_skimSurplus_changesNoActorPayout(uint256 seed) public virtual {
        _growIndex(true, 100_000e18, 365 days, 20_000);
        uint256 snap = vm.snapshotState();
        Outcome memory plain = _differentialRun(seed, false);
        vm.revertToState(snap);
        Outcome memory skimmed = _differentialRun(seed, true);
        assertEq(skimmed.actor0, plain.actor0, "every token0 actor is paid the same with the skims");
        assertEq(skimmed.actor1, plain.actor1, "every token1 actor is paid the same with the skims");
        assertEq(skimmed.collector0, plain.collector0, "the fee collector is paid the same token0");
        assertEq(skimmed.collector1, plain.collector1, "the fee collector is paid the same token1");
        assertEq(
            skimmed.recipient0, plain.recipient0 + skimmed.skimmed0, "the recipient gets exactly the skimmed token0"
        );
        assertEq(
            skimmed.recipient1, plain.recipient1 + skimmed.skimmed1, "the recipient gets exactly the skimmed token1"
        );
        assertEq(handler.windDownFailures(), 0, "every actor exits in full");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_skimThenWindDown_everyActorExitsInFull(uint256 seed) public virtual {
        _growIndex(true, 100_000e18, 365 days, 20_000);
        for (uint256 i; i < 32; ++i) {
            _walkStep(uint256(keccak256(abi.encode(seed, i))));
            _checkIdentity("walk with skims");
        }
        uint256 nonZeroBefore = handler.numSkimNonZero();
        token0.mint(address(pair), _raw(true, 1e15 + seed % 1e9));
        token1.mint(address(pair), _raw(false, 1e15 + (seed >> 64) % 1e9));
        handler.skimNow(true, 0);
        handler.skimNow(false, 0);
        assertEq(handler.numSkimNonZero(), nonZeroBefore + 2, "COVERAGE: both final skims took the ownerless surplus");
        handler.windDown();
        _check("after the handler's wind-down");
        uint256 lpHeld = lpOf(address(pair)).balanceOf(lp);
        if (lpHeld != 0) {
            vm.prank(lp);
            pair.burn(lpHeld, lp);
        }
        _check("after the last LP exit");
        console2.log("nonzero skims in the walk", handler.numSkimNonZero());
        assertEq(
            handler.skimBreaches(),
            0,
            string.concat(
                string(abi.encodePacked(handler.skimBreachTag())),
                " received=",
                vm.toString(handler.skimBreachValues(0)),
                " skimmed=",
                vm.toString(handler.skimBreachValues(1)),
                " skimmable=",
                vm.toString(handler.skimBreachValues(2)),
                " side0=",
                vm.toString(handler.skimBreachValues(4))
            )
        );
        assertEq(handler.windDownFailures(), 0, "every actor exits in full after the skims");
        for (uint256 i; i < 2; ++i) {
            (int256 ownerless,) = _v().getRoundingSurplus(i == 0);
            assertGe(ownerless, -2, "the wound-down side owes nothing its balance cannot pay");
        }
    }
}
