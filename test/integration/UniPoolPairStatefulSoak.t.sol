// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    ExecBucket,
    ExecBucketRescaledData,
    LoanId,
    LoanInfo,
    Order,
    OrderValue,
    RepayParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { CUT_FRACTION_SCALE, PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairState as StateLib } from "../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { FillHarnessBook } from "./UniPoolPairFillHarnessBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import {
    BucketKey,
    UniPoolPairInvariantHandler,
    UniPoolPairStatefulInvariantsBase
} from "./UniPoolPairStatefulInvariants.t.sol";
import { InterestCutDriftOracle, Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;
using FillHarnessBook for UniPoolPairFillHarness;

abstract contract SoakActions is UniPoolPairInvariantHandler {
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    struct OrderExit {
        address owner;
        uint256 orderId;
        MockERC20 input;
        MockERC20 output;
        bool inputIsToken0;
        uint256 inputBefore;
        uint256 outputBefore;
        uint256 sharesBefore;
        uint256 paid;
    }

    event DriveSwapBracket(bool opened, bool committed);

    function windDownLoans() external returns (uint256 repaid_) {
        repaid_ = _repayEveryLoanOf(address(this)) + _repayEveryLoanOf(delegateOwner);
        _snap();
    }

    function windDownOrders() external returns (uint256 exited_) {
        exited_ = _exitEveryOrderOf(address(this)) + _exitEveryOrderOf(delegateOwner);
        _snap();
    }

    function windDownLiquidity() external returns (uint256 closed_) {
        uint256 count = liquidityCells.length;
        for (uint256 i; i < count; ++i) {
            for (uint256 a; a < 3; ++a) {
                address actor = liquidityActor(a);
                if (liveLiquidityShares(actor, liquidityCells[i]) == 0) continue;
                _closeAtItsPreview(actor, liquidityCells[i]);
                ++closed_;
            }
        }
        _snap();
    }

    function windDownSupply() external returns (uint256 unlent_) {
        for (uint256 a; a < 3; ++a) {
            unlent_ += _unlendAtItsValue(liquidityActor(a), true);
            unlent_ += _unlendAtItsValue(liquidityActor(a), false);
        }
        _snap();
    }

    function windDownLp() external returns (uint256 burned_) {
        IERC20 lpToken = lpOf(address(pair));
        uint256 parked = lpToken.balanceOf(delegateOwner);
        if (parked != 0) {
            vm.prank(delegateOwner);
            lpToken.transfer(address(this), parked);
        }
        burned_ = lpToken.balanceOf(address(this));
        assertEq(
            burned_,
            pairViews.getLPSupply() - pairViews.getLockedLiquidity(),
            "the last burn takes every LP but the genesis lock"
        );
        pair.burn(burned_, address(this));
        lpBurns++;
        _snap();
    }

    function _executeDriveSwap(Drive memory d, uint256 amount) internal override returns (bool ok_) {
        emit DriveSwapBracket(true, false);
        ok_ = super._executeDriveSwap(d, amount);
        emit DriveSwapBracket(false, ok_);
    }

    function _repayEveryLoanOf(address owner) internal returns (uint256 repaid_) {
        LoanId[] memory ids = loanLists.ids[owner];
        for (uint256 i; i < ids.length; ++i) {
            if (!pairViews.getIsLoanActive(ids[i])) continue;
            if (_repayInFull(owner, ids[i])) ++repaid_;
        }
    }

    function _repayInFull(address owner, LoanId loanId) internal returns (bool repaid_) {
        LoanInfo memory loan = pairViews.getLoan(loanId);
        MockERC20 debtToken = loan.isToken0 ? token0 : token1;
        uint256 multiplierNow = loan.isToken0
            ? pairViews.previewInterestMultiplier0(vm.getBlockTimestamp())
            : pairViews.previewInterestMultiplier1(vm.getBlockTimestamp());
        debtToken.mint(owner, Repay._calcAmountToRepay(loan.scaledDebt, multiplierNow));
        RepayParams memory params = RepayParams({
            loanId: loanId,
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
        bytes memory batch = LoanBook.batchOf(address(pair), loanId);
        vm.prank(owner);
        debtToken.approve(address(pair), type(uint256).max);
        vm.prank(owner);
        uint256 remaining;
        bytes memory kept;
        (repaid_, remaining, kept) = pair.repay(params, batch);
        if (repaid_) assertEq(remaining, 0, "a full repay left debt behind");
        else assertFalse(pairViews.getIsLoanActive(loanId), "a repay refused a loan its own pass did not liquidate");
        LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        loanLists.sync(pairViews, owner, loanId);
    }

    function _exitEveryOrderOf(address owner) internal returns (uint256 exited_) {
        uint256[] memory ids = orderLists.ids[owner];
        for (uint256 i; i < ids.length; ++i) {
            _exitAtItsView(owner, ids[i]);
            ++exited_;
        }
    }

    function _exitAtItsView(address owner, uint256 orderId) internal {
        OrderValue memory value = pairViews.getOrderValue(orderId);
        OrderExit memory exit = _beforeExit(owner, orderId);
        bytes memory batch = OrderBook.batchOf(address(pair), orderId);
        vm.prank(owner);
        (uint256 paid, bytes memory kept) = pair.cancelOrder(orderId, 0, false, address(0), batch);
        exit.paid = paid;
        OrderBook.keep(OrderBook.BOOK, address(pair), kept);
        orderLists.sync(pairViews, owner, orderId);
        _assertExitPaidItsView(exit, value);
    }

    function _beforeExit(address owner, uint256 orderId) internal view returns (OrderExit memory exit_) {
        bool inputIsToken0 = pairViews.getOrder(orderId).inputIsToken0;
        exit_.owner = owner;
        exit_.orderId = orderId;
        exit_.inputIsToken0 = inputIsToken0;
        exit_.input = inputIsToken0 ? token0 : token1;
        exit_.output = inputIsToken0 ? token1 : token0;
        exit_.inputBefore = exit_.input.balanceOf(owner);
        exit_.outputBefore = exit_.output.balanceOf(owner);
        exit_.sharesBefore = pairViews.getSupplyPositionSharesOf(owner, inputIsToken0);
    }

    function _assertExitPaidItsView(OrderExit memory exit, OrderValue memory value) internal view {
        assertEq(pairViews.getOrder(exit.orderId).owner, address(0), "a whole cancel left its order behind");
        assertEq(
            exit.output.balanceOf(exit.owner) - exit.outputBefore,
            value.fixedOutput + value.yieldOutput,
            "an order left with other filled output than its view"
        );
        assertEq(
            exit.input.balanceOf(exit.owner) - exit.inputBefore,
            exit.paid,
            "an order's exit moved other than what it returned"
        );
        uint256 sharesAfter = pairViews.getSupplyPositionSharesOf(exit.owner, exit.inputIsToken0);
        if (sharesAfter > exit.sharesBefore) {
            assertEq(exit.paid, 0, "a re-homed exit also paid cash");
            assertEq(sharesAfter - exit.sharesBefore, value.shares, "a re-homed exit credited other than its shares");
        } else {
            assertEq(exit.paid, value.value, "an order left with other resting value than its view");
        }
    }

    function _closeAtItsPreview(address actor, int24 tick) internal {
        (uint256 preview0, uint256 preview1) = pairViews.previewLiquidityClose(actor, tick, WAD);
        vm.prank(actor);
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, WAD, address(0));
        assertEq(paid0, preview0, "a liquidity position left with other token0 than its preview");
        assertEq(paid1, preview1, "a liquidity position left with other token1 than its preview");
        assertEq(liveLiquidityShares(actor, tick), 0, "a whole close left live shares behind");
        liquidityCloses++;
    }

    function _unlendAtItsValue(address actor, bool isToken0) internal returns (uint256 unlent_) {
        (, uint128 shares, uint256 value) = pairViews.getSupplyPosition(actor, isToken0);
        if (shares == 0) return 0;
        vm.prank(actor);
        (uint256 withdrawn,) = pair.unlendShares(isToken0, shares, address(0));
        assertEq(withdrawn, value, "a lender left with other than the position's value");
        unlent_ = 1;
    }
}

contract SoakHandler is SoakActions {
    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1)
        UniPoolPairInvariantHandler(harness, mockToken0, mockToken1)
    { }
}

struct SoakPlan {
    uint256 seed;
    uint256 epochs;
    uint256 callsPerEpoch;
    uint256 epochsPerAimedRescale;
}

struct SoakFloor {
    uint256 simulatedDays;
    uint256 accrualsWithDebt;
    uint256 liquidatedTicks;
    uint256 fills;
    uint256 rescales;
    uint256 lends;
    uint256 unlends;
    uint256 lentOrders;
    uint256 lentOrderExits;
    uint256 loans;
    uint256 loanRepays;
    uint256 loanMoves;
    uint256 loanTransfers;
    uint256 liquidityDeposits;
    uint256 liquidityCloses;
}

struct SoakMark {
    Ledger[2] sides;
    uint256 clock;
    uint256 nextOrderId;
    uint256 nextLoanId;
    uint256 ordersPlaced;
    uint256 loansOpened;
}

struct SoakTally {
    uint256 start;
    uint256 calls;
    uint256 checkpoints;
    uint256 accruals;
    uint256 accrualsWithDebt0;
    uint256 accrualsWithDebt1;
    uint256 accrualsOverALiveBook;
    uint256 accrualsPastTheLendBudget;
    uint256 multiplierResets;
    uint256 liquidatedTicks;
    uint256 passes;
    uint256 fills;
    uint256 rescales;
    uint256 aimedRescales;
    uint256 aimedMisses;
    uint256 lends;
    uint256 unlends;
    uint256 lentOrdersPlaced;
    uint256 lentOrderExits;
    uint256 logsDropped;
    uint256 lowestLiveFactor;
    uint256 highestIndex;
    uint256 highestMultiplier;
    uint256 rescaledMembersChecked;
}

contract UniPoolPairStatefulSoakTest is UniPoolPairStatefulInvariantsBase, InterestCutDriftOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant LN_OF_THE_WARP_SPAN = 6_579_251_212_010_101_000;
    uint256 internal constant SHORTEST_WARP = 1 hours;
    uint256 internal constant LONGEST_WARP = 30 days;
    uint256 internal constant CALLS_PER_CHECKPOINT = 50;
    uint256 internal constant KEEP = 0;
    uint256 internal constant DROP = 1;
    uint256 internal constant PROBED = 2;

    SoakHandler internal _soak;
    SoakTally internal _tally;
    uint256[] internal _rescaledMembers;
    mapping(uint256 => bool) internal _behindARescale;
    mapping(TickId => mapping(bool => mapping(bool => mapping(uint256 => bool)))) internal _rescaleSeen;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_soak_aQuarterOfMixedActivityKeepsEveryIdentityAndWindsDownToTheLock() public {
        _walk(SoakPlan({ seed: 1, epochs: 31, callsPerEpoch: 8, epochsPerAimedRescale: 10 }));
        _assertTheWalkReached(
            SoakFloor({
                simulatedDays: 80,
                accrualsWithDebt: 8,
                liquidatedTicks: 3,
                fills: 2,
                rescales: 1,
                lends: 3,
                unlends: 8,
                lentOrders: 6,
                lentOrderExits: 4,
                loans: 6,
                loanRepays: 2,
                loanMoves: 3,
                loanTransfers: 1,
                liquidityDeposits: 12,
                liquidityCloses: 4
            })
        );
        _windDown();
        _report();
    }

    /// forge-config: default.fuzz.runs = 4
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_soak_twoYearsOfMixedActivityKeepEveryIdentityAndWindDownToTheLock(uint256 seed) public {
        _walk(SoakPlan({ seed: seed, epochs: 293, callsPerEpoch: 12, epochsPerAimedRescale: 37 }));
        _assertTheWalkReached(
            SoakFloor({
                simulatedDays: 700,
                accrualsWithDebt: 100,
                liquidatedTicks: 5,
                fills: 5,
                rescales: 0,
                lends: 20,
                unlends: 45,
                lentOrders: 10,
                lentOrderExits: 5,
                loans: 20,
                loanRepays: 20,
                loanMoves: 9,
                loanTransfers: 8,
                liquidityDeposits: 55,
                liquidityCloses: 20
            })
        );
        _windDown();
        _report();
    }

    function soakStep(uint256 word) external {
        require(msg.sender == address(this), "soak: self-call");
        SoakMark memory mark = _mark();
        _settle(mark, _dispatch(word));
        ++_tally.calls;
    }

    function soakAccrue(uint256 elapsed) external {
        require(msg.sender == address(this), "soak: self-call");
        vm.warp(vm.getBlockTimestamp() + elapsed);
        Ledger[2] memory before = _ledgers();
        bool liveBook = _aLiveBook(before);
        pair.updateState();
        _fold(KEEP);
        Ledger[2] memory afterward = _ledgers();
        _assertAccrualStep(before[0], afterward[0], elapsed);
        _assertAccrualStep(before[1], afterward[1], elapsed);
        ++_tally.accruals;
        if (before[0].totalBorrowed != 0) ++_tally.accrualsWithDebt0;
        if (before[1].totalBorrowed != 0) ++_tally.accrualsWithDebt1;
        if (liveBook) ++_tally.accrualsOverALiveBook;
    }

    function soakAimedRescale(uint256 turn) external {
        require(msg.sender == address(this), "soak: self-call");
        bool inputIsToken0 = turn & 1 == 0;
        bool lent = turn & 2 != 0;
        (bool found, uint256 offset, int24 tick) = _aTickWithoutOrders(inputIsToken0);
        if (!found) {
            ++_tally.aimedMisses;
            return;
        }
        SoakMark memory mark = _mark();
        handler.placeLimitOrder(inputIsToken0, lent, offset, _aimedSize(inputIsToken0, tick));
        _settle(mark, UniPoolPairInvariantHandler.placeLimitOrder.selector);
        uint256 amountIn =
            _pairViews().getNextOrderId() == mark.nextOrderId ? 0 : _fillLeavingHalfTheFloor(inputIsToken0, lent, tick);
        if (amountIn == 0) {
            ++_tally.aimedMisses;
            return;
        }
        uint256 rescales = _tally.rescales;
        mark = _mark();
        handler.fillWall(_bucketIndexAt(inputIsToken0, tick), amountIn);
        _settle(mark, UniPoolPairInvariantHandler.fillWall.selector);
        if (_tally.rescales > rescales) ++_tally.aimedRescales;
        else ++_tally.aimedMisses;
    }

    function soakCheckpoint() external {
        require(msg.sender == address(this), "soak: self-call");
        _assertEveryStatefulIdentity();
        _cutDriftCheck("soak checkpoint");
        _assertLiveFactorsStayInTheirDomain();
        _assertRescaledMembersKeepTheirClaims();
        ++_tally.checkpoints;
    }

    function soakSettle() external {
        require(msg.sender == address(this), "soak: self-call");
        pair.updateState();
        pair.liquidate(4096);
        _fold(KEEP);
    }

    function soakFold() external {
        require(msg.sender == address(this), "soak: self-call");
        _fold(KEEP);
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        _soak = new SoakHandler(pair, token0, token1);
        handler_ = _soak;
    }

    function _cutDriftPair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _walk(SoakPlan memory plan) internal {
        _tally.start = vm.getBlockTimestamp();
        _tally.lowestLiveFactor = RAY;
        vm.recordLogs();
        _cutDriftStart();
        uint256 word = uint256(keccak256(abi.encode("soak", plan.seed)));
        uint256 stride = 1 + _draw(word, 100) % (plan.epochs - 1);
        uint256 offset = _draw(word, 101) % plan.epochs;
        uint256 aimed;
        for (uint256 epoch; epoch < plan.epochs; ++epoch) {
            for (uint256 i; i < plan.callsPerEpoch; ++i) {
                word = uint256(keccak256(abi.encode(word)));
                this.soakStep(word);
                if (_tally.calls % CALLS_PER_CHECKPOINT == 0) this.soakCheckpoint();
            }
            if (epoch % plan.epochsPerAimedRescale == plan.epochsPerAimedRescale / 2) this.soakAimedRescale(aimed++);
            this.soakAccrue(_warpRung((stride * epoch + offset) % plan.epochs, plan.epochs));
        }
        this.soakCheckpoint();
    }

    function _warpRung(uint256 rung, uint256 rungs) internal pure returns (uint256 elapsed_) {
        uint256 quantile = (2 * rung + 1) * WAD / (2 * rungs);
        uint256 exponent = quantile * quantile / WAD * LN_OF_THE_WARP_SPAN / WAD;
        elapsed_ = SHORTEST_WARP * uint256(FixedPointMathLib.expWad(int256(exponent))) / WAD;
        if (elapsed_ > LONGEST_WARP) elapsed_ = LONGEST_WARP;
    }

    function _draw(uint256 word, uint256 index) internal pure returns (uint256 drawn_) {
        drawn_ = uint256(keccak256(abi.encode(word, index)));
    }

    function _dispatch(uint256 word) internal returns (bytes4 action_) {
        bytes4[] memory actions = _handlerSelectors();
        action_ = actions[word % actions.length];
        uint256 a = _draw(word, 0);
        uint256 b = _draw(word, 1);
        uint256 c = _draw(word, 2);
        uint256 d = _draw(word, 3);
        if (action_ == UniPoolPairInvariantHandler.warpAndAccrue.selector) {
            handler.warpAndAccrue(a);
        } else if (action_ == UniPoolPairInvariantHandler.swapExactIn.selector) {
            handler.swapExactIn(a & 1 == 1, b);
        } else if (action_ == UniPoolPairInvariantHandler.placeLimitOrder.selector) {
            handler.placeLimitOrder(a & 1 == 1, b & 1 == 1, c, d);
        } else if (action_ == UniPoolPairInvariantHandler.cancelLimitOrder.selector) {
            handler.cancelLimitOrder(a, b);
        } else if (action_ == UniPoolPairInvariantHandler.collectLimitOrder.selector) {
            handler.collectLimitOrder(a);
        } else if (action_ == UniPoolPairInvariantHandler.fillWall.selector) {
            handler.fillWall(a, b);
        } else if (action_ == UniPoolPairInvariantHandler.openLoan.selector) {
            handler.openLoan(a & 1 == 1, b, c);
        } else if (action_ == UniPoolPairInvariantHandler.repayLoan.selector) {
            handler.repayLoan(a, b);
        } else if (action_ == UniPoolPairInvariantHandler.toggleCollateralLend.selector) {
            handler.toggleCollateralLend(a);
        } else if (action_ == UniPoolPairInvariantHandler.supplyLend.selector) {
            handler.supplyLend(a & 1 == 1, b);
        } else if (action_ == UniPoolPairInvariantHandler.supplyUnlend.selector) {
            handler.supplyUnlend(a & 1 == 1, b);
        } else if (action_ == UniPoolPairInvariantHandler.liquidateSome.selector) {
            handler.liquidateSome(a);
        } else if (action_ == UniPoolPairInvariantHandler.mintLiquidity.selector) {
            handler.mintLiquidity(a);
        } else if (action_ == UniPoolPairInvariantHandler.burnLiquidity.selector) {
            handler.burnLiquidity(a);
        } else if (action_ == UniPoolPairInvariantHandler.distributeFees.selector) {
            handler.distributeFees(a);
        } else {
            _dispatchTheRest(action_, a, b, c, d);
        }
    }

    function _dispatchTheRest(bytes4 action, uint256 a, uint256 b, uint256 c, uint256 d) internal {
        if (action == UniPoolPairInvariantHandler.transferLoanToDelegate.selector) {
            handler.transferLoanToDelegate(a);
        } else if (action == UniPoolPairInvariantHandler.transferLoanDelegated.selector) {
            handler.transferLoanDelegated(a);
        } else if (action == UniPoolPairInvariantHandler.repayLoanDelegated.selector) {
            handler.repayLoanDelegated(a, b);
        } else if (action == UniPoolPairInvariantHandler.supplyLendShares.selector) {
            handler.supplyLendShares(a & 1 == 1, b);
        } else if (action == UniPoolPairInvariantHandler.supplyUnlendAssets.selector) {
            handler.supplyUnlendAssets(a & 1 == 1, b);
        } else if (action == UniPoolPairInvariantHandler.openLoanBatch.selector) {
            handler.openLoanBatch(a & 1 == 1, b, c, uint8(d));
        } else if (action == UniPoolPairInvariantHandler.burnLiquidityDelegated.selector) {
            handler.burnLiquidityDelegated(a);
        } else if (action == UniPoolPairInvariantHandler.placeLimitOrderBatch.selector) {
            handler.placeLimitOrderBatch(a);
        } else if (action == UniPoolPairInvariantHandler.exitLimitOrderBatch.selector) {
            handler.exitLimitOrderBatch(a);
        } else if (action == UniPoolPairInvariantHandler.moveLoan.selector) {
            handler.moveLoan(a, int256(b));
        } else if (action == UniPoolPairInvariantHandler.moveLoanDelegated.selector) {
            handler.moveLoanDelegated(a, int256(b));
        } else if (action == UniPoolPairInvariantHandler.placeLiquidityPosition.selector) {
            handler.placeLiquidityPosition(a, b, c);
        } else if (action == UniPoolPairInvariantHandler.closeLiquidityPosition.selector) {
            handler.closeLiquidityPosition(a, b, c);
        } else if (action == UniPoolPairInvariantHandler.transferLiquidityPosition.selector) {
            handler.transferLiquidityPosition(a, b, c, d);
        } else if (action == UniPoolPairInvariantHandler.transferOrderToDelegate.selector) {
            handler.transferOrderToDelegate(a);
        } else if (action == UniPoolPairInvariantHandler.transferOrderDelegated.selector) {
            handler.transferOrderDelegated(a);
        } else if (action == UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector) {
            handler.crashPastTheLowestLoan(a & 1 == 1);
        } else {
            revert("soak: a handler action the walk cannot dispatch");
        }
    }

    function _ledgers() internal view returns (Ledger[2] memory sides_) {
        sides_[0] = pair.ledger0();
        sides_[1] = pair.ledger1();
    }

    function _mark() internal view returns (SoakMark memory mark_) {
        mark_.sides = _ledgers();
        mark_.clock = vm.getBlockTimestamp();
        mark_.nextOrderId = _pairViews().getNextOrderId();
        mark_.nextLoanId = LoanId.unwrap(_pairViews().getNextLoanId());
        mark_.ordersPlaced = handler.ordersPlaced();
        mark_.loansOpened = handler.loansOpened();
    }

    function _settle(SoakMark memory mark, bytes4 action) internal {
        Ledger[2] memory sides = _ledgers();
        uint256 nextOrderId = _pairViews().getNextOrderId();
        uint256 nextLoanId = LoanId.unwrap(_pairViews().getNextLoanId());
        bool moved = keccak256(abi.encode(sides)) != keccak256(abi.encode(mark.sides))
            || nextOrderId != mark.nextOrderId || nextLoanId != mark.nextLoanId;
        _fold(action == UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector ? PROBED : moved ? KEEP : DROP);
        _trackIndexes(mark, sides);
        _trackBook(mark, sides, action);
        _assertIdsGrowWithTheBook(mark, nextOrderId, nextLoanId);
    }

    function _fold(uint256 mode) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (mode != KEEP) _dropUncommittedLogs(logs, mode == PROBED);
        _cutDriftFold(logs);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            _count(logs[i]);
        }
    }

    function _dropUncommittedLogs(Vm.Log[] memory logs, bool bracketed) internal {
        bool committed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (
                bracketed && logs[i].emitter == address(handler)
                    && logs[i].topics[0] == SoakActions.DriveSwapBracket.selector
            ) {
                (bool opened,) = abi.decode(logs[i].data, (bool, bool));
                committed = opened && _bracketCommitted(logs, i + 1);
            } else if (
                !committed && logs[i].emitter == address(pair)
                    && logs[i].topics[0] != IUniPoolPairCore.AccrualSync.selector
            ) {
                logs[i].emitter = address(0);
                ++_tally.logsDropped;
            }
        }
    }

    function _bracketCommitted(Vm.Log[] memory logs, uint256 from) internal view returns (bool committed_) {
        for (uint256 i = from; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].emitter != address(handler)) continue;
            if (logs[i].topics[0] != SoakActions.DriveSwapBracket.selector) continue;
            (, committed_) = abi.decode(logs[i].data, (bool, bool));
            return committed_;
        }
    }

    function _count(Vm.Log memory log) internal {
        bytes32 topic = log.topics[0];
        if (topic == IUniPoolPairCore.LiquidatedTick.selector) {
            ++_tally.liquidatedTicks;
        } else if (topic == IUniPoolPairCore.LiquidationCommitted.selector) {
            ++_tally.passes;
        } else if (topic == IUniPoolPairCore.TickFilled.selector) {
            ++_tally.fills;
        } else if (topic == IUniPoolPairCore.ExecBucketRescaled.selector) {
            _onRescale(TickId.wrap(uint256(log.topics[1])), abi.decode(log.data, (ExecBucketRescaledData)));
        }
    }

    function _trackIndexes(SoakMark memory mark, Ledger[2] memory sides) internal {
        bool sameBlock = vm.getBlockTimestamp() == mark.clock;
        for (uint256 i; i < 2; ++i) {
            _assertIndexesStayInTheirRanges(mark.sides[i], sides[i]);
            if (!sameBlock) continue;
            assertEq(sides[i].supplyIndex, mark.sides[i].supplyIndex, "a supply index moved within a block");
            if (sides[i].interestMultiplier != mark.sides[i].interestMultiplier) {
                assertEq(sides[i].interestMultiplier, RAY, "a multiplier moved within a block other than by its reset");
                assertTrue(
                    mark.sides[i].totalBorrowed == 0 || sides[i].totalBorrowed == 0,
                    "a multiplier reset within a block on a side that kept its debt"
                );
            }
        }
    }

    function _trackBook(SoakMark memory mark, Ledger[2] memory sides, bytes4 action) internal {
        bool exit = action == UniPoolPairInvariantHandler.cancelLimitOrder.selector
            || action == UniPoolPairInvariantHandler.exitLimitOrderBatch.selector;
        for (uint256 i; i < 2; ++i) {
            if (sides[i].supplyBalance > mark.sides[i].supplyBalance) ++_tally.lends;
            if (sides[i].supplyBalance < mark.sides[i].supplyBalance) ++_tally.unlends;
            if (sides[i].lentOrderTotal > mark.sides[i].lentOrderTotal) ++_tally.lentOrdersPlaced;
            if (exit && sides[i].lentOrderTotal < mark.sides[i].lentOrderTotal) ++_tally.lentOrderExits;
        }
    }

    function _assertIdsGrowWithTheBook(SoakMark memory mark, uint256 nextOrderId, uint256 nextLoanId) internal view {
        assertEq(
            nextOrderId - mark.nextOrderId,
            handler.ordersPlaced() - mark.ordersPlaced,
            "the order ids issued are not one per placed order"
        );
        assertEq(
            nextLoanId - mark.nextLoanId,
            handler.loansOpened() - mark.loansOpened,
            "the loan ids issued are not one per opened loan"
        );
        for (uint256 id = mark.nextOrderId; id < nextOrderId; ++id) {
            assertEq(_pairViews().getOrder(id).owner, address(handler), "a new order id does not read its order");
        }
        for (uint256 id = mark.nextLoanId; id < nextLoanId; ++id) {
            assertEq(
                _pairViews().getLoan(LoanId.wrap(id)).owner, address(handler), "a new loan id does not read its loan"
            );
        }
    }

    function _assertIndexesStayInTheirRanges(Ledger memory was, Ledger memory is_) internal {
        assertGe(is_.supplyIndex, was.supplyIndex, "a supply index decreased");
        assertGe(is_.supplyIndex, RAY, "a supply index under its genesis value");
        assertGe(is_.interestMultiplier, RAY, "an interest multiplier under RAY");
        assertLe(is_.interestMultiplier, StateLib.MAX_INTEREST_MULTIPLIER, "an interest multiplier over its cap");
        if (is_.interestMultiplier < was.interestMultiplier) {
            assertEq(is_.interestMultiplier, RAY, "an interest multiplier decreased other than by its reset");
            ++_tally.multiplierResets;
        }
        assertLt(is_.interestCutFraction, CUT_FRACTION_SCALE, "a carried cut fraction reached a whole unit");
        if (is_.supplyIndex > _tally.highestIndex) _tally.highestIndex = is_.supplyIndex;
        if (is_.interestMultiplier > _tally.highestMultiplier) _tally.highestMultiplier = is_.interestMultiplier;
    }

    function _assertAccrualStep(Ledger memory was, Ledger memory is_, uint256 elapsed) internal {
        _assertIndexesStayInTheirRanges(was, is_);
        if (is_.totalBorrowed == 0) {
            assertEq(is_.scaledBorrow, 0, "an accrued side without debt keeps scaled debt");
            assertEq(is_.interestMultiplier, RAY, "an accrued side without debt keeps its multiplier");
            assertEq(is_.unrealizedInterestCut, 0, "an accrued side without debt keeps a tracked cut");
            assertEq(is_.interestCutFraction, 0, "an accrued side without debt keeps a carried cut");
        }
        if (is_.interestMultiplier < was.interestMultiplier) {
            assertEq(was.totalBorrowed, 0, "a multiplier reset on a side in debt");
            assertEq(is_.supplyIndex, was.supplyIndex, "a multiplier reset moved the supply index");
            return;
        }
        uint256 deltaM = is_.interestMultiplier - was.interestMultiplier;
        assertLe(
            is_.interestMultiplier,
            was.interestMultiplier.fullMulDivUp(RAY + StateLib.MAX_INTEREST_RATE_RAY.mulDivUp(elapsed, 365 days), RAY),
            "a multiplier grew faster than the rate cap"
        );
        _assertProtocolShare(was, is_, deltaM);
        _assertSupplierShare(was, is_, deltaM);
        assertGe(_receivable(is_), _receivable(was), "an accrual step lowered the supplier receivable");
    }

    function _assertProtocolShare(Ledger memory was, Ledger memory is_, uint256 deltaM) internal pure {
        uint256 booked = is_.unrealizedInterestCut - was.unrealizedInterestCut;
        assertEq(
            is_.protocolFeesAccumulated - was.protocolFeesAccumulated,
            booked,
            "an accrual booked other than its cut into the fee pot"
        );
        assertEq(
            booked * CUT_FRACTION_SCALE + is_.interestCutFraction,
            was.interestCutFraction
                + was.scaledBorrow.fullMulDiv(deltaM * was.protocolInterestFeePips * CUT_FRACTION_SCALE, RAY * PIPS),
            "an accrual booked or carried other than the protocol's exact share"
        );
    }

    function _assertSupplierShare(Ledger memory was, Ledger memory is_, uint256 deltaM) internal {
        uint256 step = is_.supplyIndex - was.supplyIndex;
        if (was.totalSupplyShares == 0) {
            assertEq(step, 0, "an index moved with no share to credit");
            return;
        }
        uint256 exact =
            was.scaledBorrow.fullMulDiv(deltaM * (PIPS - was.protocolInterestFeePips), PIPS * was.totalSupplyShares);
        bool reserveUntouched = is_.reserveShares == was.reserveShares && is_.reserveDust == was.reserveDust
            && is_.reserveDustFraction == was.reserveDustFraction;
        if (reserveUntouched) {
            assertEq(step, exact, "an accrual credited the suppliers other than their exact share");
            return;
        }
        ++_tally.accrualsPastTheLendBudget;
        assertLe(step, exact, "a capped accrual credited the lent shares more than their uncapped step");
        assertLe(
            was.totalSupplyShares * step + _reserveValueRay(is_) - _reserveValueRay(was) - was.reserveShares * step,
            was.totalSupplyShares * exact,
            "a capped accrual credited more than the step it splits"
        );
    }

    function _reserveValueRay(Ledger memory l) internal pure returns (uint256 value_) {
        value_ = uint256(l.reserveShares) * l.supplyIndex + l.reserveDustFraction + uint256(l.reserveDust) * RAY;
    }

    function _receivable(Ledger memory l) internal pure returns (uint256 receivable_) {
        receivable_ = SupplyIndex._supplierUnpaidInterest(
            l.scaledBorrow, l.interestMultiplier, l.totalBorrowed, l.unrealizedInterestCut, l.interestCutFraction
        );
    }

    function _aLiveBook(Ledger[2] memory sides) internal view returns (bool live_) {
        if (sides[0].totalBorrowed == 0 && sides[1].totalBorrowed == 0) return false;
        if (sides[0].orderBalance == 0 && sides[1].orderBalance == 0) return false;
        uint256 count = handler.liquidityCellCount();
        for (uint256 i; i < count; ++i) {
            if (_pairViews().getFlipCell(handler.liquidityCellAt(i)).totalShares != 0) return true;
        }
    }

    function _aTickWithoutOrders(bool inputIsToken0) internal view returns (bool found_, uint256 offset_, int24 tick_) {
        int24 spotTick = _spotTick();
        for (offset_ = 12; offset_ <= 60; ++offset_) {
            tick_ = inputIsToken0 ? spotTick - int24(int256(offset_)) : spotTick + int24(int256(offset_));
            ExecBucket memory lent = _pairViews().getExecBucket(tick_, inputIsToken0);
            ExecBucket memory plain = _pairViews().getExecBucketDead(tick_, inputIsToken0);
            if (lent.count == 0 && plain.count == 0 && plain.potNorm == 0) return (true, offset_, tick_);
        }
        return (false, 0, 0);
    }

    function _aimedSize(bool inputIsToken0, int24 tick) internal view returns (uint256 size_) {
        uint256 price = TickMath._calcPriceAtTick(tick, tickGrid);
        uint256 payable_ =
            inputIsToken0 ? uint256(170_000e18).fullMulDiv(price, WAD) : uint256(170_000e18).fullMulDiv(WAD, price);
        size_ = FixedPointMathLib.min(90_000e18, payable_);
    }

    function _fillLeavingHalfTheFloor(bool inputIsToken0, bool lent, int24 tick)
        internal
        view
        returns (uint256 amountIn_)
    {
        ExecBucket memory bucket = lent
            ? _pairViews().getExecBucket(tick, inputIsToken0)
            : _pairViews().getExecBucketDead(tick, inputIsToken0);
        if (bucket.remainingFactor < ExecMath.RESCALE_FLOOR) return 0;
        uint256 resting = lent
            ? SupplyIndex._toUnderlying(
                ExecMath._bucketResting(bucket.orderNormShares, bucket.remainingFactor),
                (inputIsToken0 ? pair.ledger0() : pair.ledger1()).supplyIndex
            )
            : ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor);
        uint256 keep = resting.fullMulDivUp(ExecMath.RESCALE_FLOOR / 2, bucket.remainingFactor);
        (uint128 min0, uint128 min1) = _pairViews().getMinTokenAmounts();
        if (keep < 2 * uint256(inputIsToken0 ? min0 : min1)) return 0;
        uint256 net = Sweep._outToInCeil(inputIsToken0, resting - keep, TickMath._calcPriceAtTick(tick, tickGrid), 1, 1);
        (uint24 lpFee, uint24 protocolFee,) = _pairViews().getFeesPips();
        amountIn_ = net.fullMulDivUp(PIPS, PIPS - lpFee - protocolFee) + 1;
        if (amountIn_ > 200_000e18) amountIn_ = 0;
    }

    function _bucketIndexAt(bool inputIsToken0, int24 tick) internal view returns (uint256 index_) {
        for (index_ = handler.bucketCount(); index_ > 0; --index_) {
            BucketKey memory key = handler.bucketAt(index_ - 1);
            if (key.inputIsToken0 == inputIsToken0 && key.tick == tick) return index_ - 1;
        }
        revert("soak: the aimed order's bucket is not in the handler's list");
    }

    function _onRescale(TickId bucketTickId, ExecBucketRescaledData memory data) internal {
        ExecBucket memory bucket = _bucketAt(
            data.inputIsToken0,
            data.isLent,
            int24(int256(TickId.unwrap(bucketTickId)) >> 232),
            uint232(TickId.unwrap(bucketTickId))
        );
        if (bucket.scale < data.scale || _rescaleSeen[bucketTickId][data.inputIsToken0][data.isLent][data.scale]) {
            return;
        }
        _rescaleSeen[bucketTickId][data.inputIsToken0][data.isLent][data.scale] = true;
        ++_tally.rescales;
        _registerMembersBehind(address(handler), bucketTickId, data);
        _registerMembersBehind(handler.delegateOwner(), bucketTickId, data);
    }

    function _registerMembersBehind(address owner, TickId bucketTickId, ExecBucketRescaledData memory data) internal {
        uint256[] memory ids = handler.ordersOf(owner);
        for (uint256 i; i < ids.length; ++i) {
            if (_behindARescale[ids[i]]) continue;
            Order memory order = _pairViews().getOrder(ids[i]);
            if (order.inputIsToken0 != data.inputIsToken0 || order.isLent != data.isLent) continue;
            if (TickId.unwrap(Ticks._calcTickId(order.tick, order.bucketVersion)) != TickId.unwrap(bucketTickId)) {
                continue;
            }
            _behindARescale[ids[i]] = true;
            _rescaledMembers.push(ids[i]);
        }
    }

    function _assertLiveFactorsStayInTheirDomain() internal {
        uint256 count = handler.bucketCount();
        for (uint256 i; i < count; ++i) {
            BucketKey memory key = handler.bucketAt(i);
            uint232 live = key.isLent
                ? _pairViews().getExecTickVersion(key.tick, key.inputIsToken0)
                : _pairViews().getExecTickVersionDead(key.tick, key.inputIsToken0);
            if (live != key.version) continue;
            ExecBucket memory bucket = key.isLent
                ? _pairViews().getExecBucket(key.tick, key.inputIsToken0)
                : _pairViews().getExecBucketDead(key.tick, key.inputIsToken0);
            if (bucket.remainingFactor == 0) continue;
            assertGe(bucket.remainingFactor, ExecMath.RESCALE_FLOOR, "a live factor under the rescale floor");
            assertLe(bucket.remainingFactor, RAY, "a live factor over the full factor");
            if (bucket.count != 0 && bucket.remainingFactor < _tally.lowestLiveFactor) {
                _tally.lowestLiveFactor = bucket.remainingFactor;
            }
        }
    }

    function _assertRescaledMembersKeepTheirClaims() internal {
        uint256 count = _rescaledMembers.length;
        for (uint256 i; i < count; ++i) {
            uint256 orderId = _rescaledMembers[i];
            Order memory order = _pairViews().getOrder(orderId);
            if (order.owner == address(0)) continue;
            _assertMemberKeepsItsClaim(orderId, order);
            ++_tally.rescaledMembersChecked;
        }
    }

    function _assertMemberKeepsItsClaim(uint256 orderId, Order memory order) internal view {
        ExecBucket memory slot = _bucketAt(order.inputIsToken0, order.isLent, order.tick, order.bucketVersion);
        assertLe(pair.memberOutput(orderId), slot.outputOwed, "a member behind a rescale claims more than its pot");
        uint232 live = order.isLent
            ? _pairViews().getExecTickVersion(order.tick, order.inputIsToken0)
            : _pairViews().getExecTickVersionDead(order.tick, order.inputIsToken0);
        if (live != order.bucketVersion) return;
        ExecBucket memory bucket = order.isLent
            ? _pairViews().getExecBucket(order.tick, order.inputIsToken0)
            : _pairViews().getExecBucketDead(order.tick, order.inputIsToken0);
        uint256 lag = bucket.scale - order.entryScale;
        uint256 quantity = order.isLent ? order.inputShares : order.inputAmount;
        uint256 exact =
            lag >= 12 ? 0 : quantity.fullMulDiv(bucket.remainingFactor, order.entryFactor) / ExecMath.SCALE_STEP ** lag;
        (uint256 principal, uint256 shares,) = pair.memberResting(orderId);
        uint256 resting = order.isLent ? shares : principal;
        assertLe(resting, exact, "a member behind a rescale rests on more than its exact share");
        assertLe(exact - resting, 1, "a rescale cost a member more than one unit of its resting");
    }

    function _bucketAt(bool inputIsToken0, bool isLent, int24 tick, uint232 version)
        internal
        view
        returns (ExecBucket memory bucket_)
    {
        bucket_ = inputIsToken0
            ? (isLent ? pair.getExecBucket0AtVersion(tick, version) : pair.getExecBucketDead0AtVersion(tick, version))
            : (isLent ? pair.getExecBucket1AtVersion(tick, version) : pair.getExecBucketDead1AtVersion(tick, version));
    }

    function _windDown() internal {
        this.soakSettle();
        _soak.windDownLoans();
        this.soakFold();
        _soak.windDownOrders();
        this.soakFold();
        _soak.windDownLiquidity();
        this.soakFold();
        _soak.windDownSupply();
        this.soakFold();
        IERC20 lpToken = lpOf(address(pair));
        uint256 held = lpToken.balanceOf(lp);
        vm.prank(lp);
        lpToken.transfer(address(handler), held);
        _soak.windDownLp();
        this.soakFold();
        pair.distributeProtocolFees();
        this.soakFold();
        this.soakCheckpoint();
        _assertWoundDownToTheLock(true);
        _assertWoundDownToTheLock(false);
        assertEq(
            _pairViews().getLPSupply(),
            _pairViews().getLockedLiquidity(),
            "LP is left outstanding past the genesis lock"
        );
    }

    function _assertWoundDownToTheLock(bool isToken0) internal view {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        string memory side = isToken0 ? " on token0" : " on token1";
        assertEq(l.totalBorrowed, 0, string.concat("a debt outlived the wind-down", side));
        assertEq(l.scaledBorrow, 0, string.concat("scaled debt outlived the wind-down", side));
        assertEq(l.collateralBalance, 0, string.concat("collateral outlived the wind-down", side));
        assertEq(l.orderBalance, 0, string.concat("order escrow outlived the wind-down", side));
        assertEq(l.supplyBalance, 0, string.concat("a lender's principal outlived the wind-down", side));
        assertEq(l.fillClaimsOwed, 0, string.concat("a fill claim outlived the wind-down", side));
        assertEq(l.lentOrderTotal, 0, string.concat("lent order escrow outlived the wind-down", side));
        assertEq(l.lentCollatTotal, 0, string.concat("lent collateral outlived the wind-down", side));
        assertEq(l.unrealizedInterestCut, 0, string.concat("an interest cut outlived the wind-down", side));
        assertEq(l.protocolFeesAccumulated, 0, string.concat("protocol fees outlived the distribution", side));
        assertEq(l.totalSupplyShares, l.reserveShares, string.concat("supply shares outlived the wind-down", side));
        (int256 ownerless,) = _pairViews().getRoundingSurplus(isToken0);
        assertGe(ownerless, 0, string.concat("the pair holds less than it owes", side));
    }

    function _assertTheWalkReached(SoakFloor memory floor) internal view {
        assertGe(_simulatedDays(), floor.simulatedDays, "the walk spans too few days");
        assertGe(_tally.accrualsWithDebt0, floor.accrualsWithDebt, "too few accruals carried token0 debt");
        assertGe(_tally.accrualsWithDebt1, floor.accrualsWithDebt, "too few accruals carried token1 debt");
        assertGe(_tally.accrualsOverALiveBook, floor.accrualsWithDebt, "too few accruals ran over resting orders");
        assertGe(_tally.liquidatedTicks, floor.liquidatedTicks, "too few ticks were liquidated");
        assertGe(_tally.fills, floor.fills, "too few walls were filled");
        assertGe(_tally.rescales, floor.rescales, "no accumulator was rescaled");
        assertGe(_tally.lends, floor.lends, "too few lends");
        assertGe(_tally.unlends, floor.unlends, "too few unlends");
        assertGe(_tally.lentOrdersPlaced, floor.lentOrders, "too few lent orders were placed");
        assertGe(_tally.lentOrderExits, floor.lentOrderExits, "too few lent orders were exited");
        assertGe(handler.loansOpened(), floor.loans, "too few loans were opened");
        assertGe(handler.loanRepays(), floor.loanRepays, "too few loans were repaid");
        assertGe(handler.loanMoves(), floor.loanMoves, "too few loans were moved");
        assertGe(handler.loanTransfers(), floor.loanTransfers, "too few loans were transferred");
        assertGe(handler.liquidityDeposits(), floor.liquidityDeposits, "too few liquidity positions were opened");
        assertGe(handler.liquidityCloses(), floor.liquidityCloses, "too few liquidity positions were closed");
    }

    function _report() internal view {
        console.log("calls / checkpoints / days:", _tally.calls, _tally.checkpoints, _simulatedDays());
        console.log(
            "accruals / with debt0 / with debt1:", _tally.accruals, _tally.accrualsWithDebt0, _tally.accrualsWithDebt1
        );
        console.log(
            "accruals over a live book / past the lend budget / resets:",
            _tally.accrualsOverALiveBook,
            _tally.accrualsPastTheLendBudget,
            _tally.multiplierResets
        );
        console.log("liquidated ticks / passes / fills:", _tally.liquidatedTicks, _tally.passes, _tally.fills);
        console.log("rescales / aimed / aimed misses:", _tally.rescales, _tally.aimedRescales, _tally.aimedMisses);
        console.log("rescaled members / checks:", _rescaledMembers.length, _tally.rescaledMembersChecked);
        console.log("lowest live factor:", _tally.lowestLiveFactor);
        console.log("lends / unlends:", _tally.lends, _tally.unlends);
        console.log(
            "orders placed / lent placed / lent exits:",
            handler.ordersPlaced(),
            _tally.lentOrdersPlaced,
            _tally.lentOrderExits
        );
        console.log("loans opened / uncommitted logs dropped:", handler.loansOpened(), _tally.logsDropped);
        console.log("highest index / multiplier:", _tally.highestIndex, _tally.highestMultiplier);
        console.log(
            "handler: wall fills / repays / moves:", handler.wallFills(), handler.loanRepays(), handler.loanMoves()
        );
        console.log(
            "handler: transfers / liq deposits / closes:",
            handler.loanTransfers(),
            handler.liquidityDeposits(),
            handler.liquidityCloses()
        );
        _reportSide(true);
        _reportSide(false);
    }

    function _reportSide(bool isToken0) internal view {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        (int256 ownerless, uint256 skimmable) = _pairViews().getRoundingSurplus(isToken0);
        console.log(isToken0 ? "END token0" : "END token1");
        console.log(
            "  balance / pricingReserve:", (isToken0 ? token0 : token1).balanceOf(address(pair)), l.pricingReserve
        );
        console.log("  ownerless / skimmable:", vm.toString(ownerless), skimmable);
        console.log("  order / collateral / supply:", l.orderBalance, l.collateralBalance, l.supplyBalance);
        console.log(
            "  fillClaims / fees / tss-reserveShares:",
            l.fillClaimsOwed,
            l.protocolFeesAccumulated,
            l.totalSupplyShares - l.reserveShares
        );
        console.log("  lentOrder / lentCollat / fronted:", l.lentOrderTotal, l.lentCollatTotal, l.frontedYield);
        console.log("  borrowed / scaled / M:", l.totalBorrowed, l.scaledBorrow, l.interestMultiplier);
        console.log("  cut / carry / reserveDust:", l.unrealizedInterestCut, l.interestCutFraction, l.reserveDust);
        console.log("  frontedYield signed:", vm.toString(int256(_pairViews().getFrontedYield(isToken0))));
    }

    function _simulatedDays() internal view returns (uint256 days_) {
        days_ = (vm.getBlockTimestamp() - _tally.start) / 1 days;
    }
}
