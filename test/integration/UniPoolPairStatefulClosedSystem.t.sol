// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console } from "forge-std/console.sol";

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { SealableMintToken } from "../utils/SealableMintToken.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { LoanTickKey, UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

struct ClosedBaseline {
    bool set;
    uint256 held0;
    uint256 held1;
    uint256 spot;
    uint256 priceScale;
    uint256 liquidations;
}

struct ClosedGain {
    uint256 round;
    uint256 held0Before;
    uint256 held1Before;
    uint256 held0After;
    uint256 held1After;
    uint256 spot;
}

abstract contract ClosedSystemActions is UniPoolPairInvariantHandler {
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    ClosedBaseline internal closedBaseline;
    ClosedGain internal closedFirstGain;
    uint256 internal closedLiquidationsSeen;
    bool internal closedLiquidatedSinceTheBaseline;
    bool internal closedScaleMovedSinceTheBaseline;
    bool internal closedExitRefused;

    uint256 public closedRounds;
    uint256 public closedRoundsIncomplete;
    uint256 public closedRoundsMeasured;
    uint256 public closedRoundsAcrossARepeg;
    uint256 public closedRoundsAcrossALiquidation;
    uint256 public closedRoundsThatLeftTheUsersRicher;
    uint256 public closedParetoGainsAcrossARepegOrALiquidation;
    uint256 public closedResiduesAfterAWindDown;
    uint256 public closedLoansRepaid;
    uint256 public closedOrdersExited;
    uint256 public closedPositionsClosed;
    uint256 public closedSuppliesWithdrawn;
    uint256 public closedLpBurns;
    uint256 public closedLargestLossWad;

    function windDown(uint256) external {
        pairViews.updateState();
        closedExitRefused = false;
        _closedRepayEveryLoanOf(address(this));
        _closedRepayEveryLoanOf(delegateOwner);
        _closedExitEveryOrderOf(address(this));
        _closedExitEveryOrderOf(delegateOwner);
        _closedCloseEveryPosition();
        _closedWithdrawEverySupply();
        _closedBurnEveryShare();
        _snap();
        _closedSettleTheRound();
    }

    function closedHeld() public view returns (uint256 held0_, uint256 held1_) {
        for (uint256 a; a < 3; ++a) {
            held0_ += token0.balanceOf(liquidityActor(a));
            held1_ += token1.balanceOf(liquidityActor(a));
        }
    }

    function closedBaselineOf() external view returns (ClosedBaseline memory baseline_) {
        baseline_ = closedBaseline;
    }

    function closedFirstGainOf() external view returns (ClosedGain memory gain_) {
        gain_ = closedFirstGain;
    }

    function closedRoundIsOnAFixedCurve() external view returns (bool fixed_) {
        fixed_ = !closedLiquidatedSinceTheBaseline && !closedScaleMovedSinceTheBaseline;
    }

    function _snap() internal virtual override {
        super._snap();
        uint256 liquidations = _closedLiquidations();
        if (liquidations != closedLiquidationsSeen) closedLiquidatedSinceTheBaseline = true;
        closedLiquidationsSeen = liquidations;
        if (closedBaseline.set && _closedPriceScale() != closedBaseline.priceScale) {
            closedScaleMovedSinceTheBaseline = true;
        }
    }

    function _closedSettleTheRound() internal {
        closedRounds++;
        if (closedExitRefused) {
            closedRoundsIncomplete++;
            return;
        }
        if (!_closedNothingIsLeftOwed()) closedResiduesAfterAWindDown++;
        (uint256 held0, uint256 held1) = closedHeld();
        ClosedBaseline memory base = closedBaseline;
        if (base.set) _closedJudge(base, held0, held1);
        closedBaseline = ClosedBaseline({
            set: true,
            held0: held0,
            held1: held1,
            spot: pair.spotWad(),
            priceScale: _closedPriceScale(),
            liquidations: closedLiquidationsSeen
        });
        closedLiquidatedSinceTheBaseline = false;
        closedScaleMovedSinceTheBaseline = false;
    }

    function _closedJudge(ClosedBaseline memory base, uint256 held0, uint256 held1) internal {
        if (closedLiquidatedSinceTheBaseline || closedScaleMovedSinceTheBaseline) {
            if (closedLiquidatedSinceTheBaseline) closedRoundsAcrossALiquidation++;
            else closedRoundsAcrossARepeg++;
            bool pareto = held0 >= base.held0 && held1 >= base.held1 && (held0 > base.held0 || held1 > base.held1);
            if (pareto) closedParetoGainsAcrossARepegOrALiquidation++;
            return;
        }
        closedRoundsMeasured++;
        int256 gain = (int256(held0) - int256(base.held0)) * int256(PRECISION0 * WAD)
            + (int256(held1) - int256(base.held1)) * int256(PRECISION1 * base.spot);
        if (gain > 0) {
            if (closedRoundsThatLeftTheUsersRicher == 0) {
                closedFirstGain = ClosedGain({
                    round: closedRounds,
                    held0Before: base.held0,
                    held1Before: base.held1,
                    held0After: held0,
                    held1After: held1,
                    spot: base.spot
                });
            }
            closedRoundsThatLeftTheUsersRicher++;
        } else if (uint256(-gain) / WAD > closedLargestLossWad) {
            closedLargestLossWad = uint256(-gain) / WAD;
        }
    }

    function _closedRepayEveryLoanOf(address owner) internal {
        LoanId[] memory ids = loanLists.ids[owner];
        for (uint256 i; i < ids.length; ++i) {
            if (!pairViews.getIsLoanActive(ids[i])) continue;
            _closedRepayInFull(owner, ids[i]);
        }
    }

    function _closedRepayInFull(address owner, LoanId loanId) internal {
        LoanInfo memory loan = pairViews.getLoan(loanId);
        if (loan.owner != owner || loan.amount == 0) return;
        MockERC20 debtToken = loan.isToken0 ? token0 : token1;
        uint256 multiplierNow = loan.isToken0
            ? pairViews.previewInterestMultiplier0(vm.getBlockTimestamp())
            : pairViews.previewInterestMultiplier1(vm.getBlockTimestamp());
        uint256 due = Repay._calcAmountToRepay(loan.scaledDebt, multiplierNow) + 2;
        if (owner != address(this)) {
            debtToken.transfer(owner, due);
            vm.prank(owner);
            debtToken.approve(address(pair), type(uint256).max);
        }
        RepayParams memory params = RepayParams({
            loanId: loanId,
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
        bytes memory batch = LoanBook.batchOf(address(pair), loanId);
        if (owner != address(this)) vm.prank(owner);
        try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            loanLists.sync(pairViews, owner, loanId);
            closedLoansRepaid++;
        } catch (bytes memory err) {
            _closedRefused(err);
        }
    }

    function _closedExitEveryOrderOf(address owner) internal {
        uint256[] memory ids = orderLists.ids[owner];
        for (uint256 i; i < ids.length; ++i) {
            if (pairViews.getOrder(ids[i]).owner != owner) continue;
            _closedExitOrder(owner, ids[i]);
        }
    }

    function _closedExitOrder(address owner, uint256 orderId) internal {
        bytes memory batch = OrderBook.batchOf(address(pair), orderId);
        if (owner != address(this)) vm.prank(owner);
        try pair.cancelOrder(orderId, 0, false, address(0), batch) returns (uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            orderLists.sync(pairViews, owner, orderId);
            closedOrdersExited++;
        } catch (bytes memory cancelErr) {
            _acceptTypedRevert(cancelErr);
            if (owner != address(this)) vm.prank(owner);
            try pair.collectOrder(orderId, address(0), batch) returns (uint256, uint256, bytes memory kept) {
                OrderBook.keep(OrderBook.BOOK, address(pair), kept);
                orderLists.sync(pairViews, owner, orderId);
                closedOrdersExited++;
            } catch (bytes memory err) {
                _closedRefused(err);
            }
        }
    }

    function _closedCloseEveryPosition() internal {
        uint256 count = liquidityCells.length;
        for (uint256 i; i < count; ++i) {
            for (uint256 a; a < 3; ++a) {
                address actor = liquidityActor(a);
                if (liveLiquidityShares(actor, liquidityCells[i]) == 0) continue;
                vm.prank(actor);
                try pair.closeLiquidity(liquidityCells[i], WAD, address(0)) {
                    closedPositionsClosed++;
                } catch (bytes memory err) {
                    _closedRefused(err);
                }
            }
        }
    }

    function _closedWithdrawEverySupply() internal {
        for (uint256 a; a < 3; ++a) {
            _closedWithdrawSupply(liquidityActor(a), true);
            _closedWithdrawSupply(liquidityActor(a), false);
        }
    }

    function _closedWithdrawSupply(address actor, bool isToken0) internal {
        (, uint128 shares,) = pairViews.getSupplyPosition(actor, isToken0);
        if (shares == 0) return;
        vm.prank(actor);
        try pair.unlendShares(isToken0, shares, address(0)) {
            closedSuppliesWithdrawn++;
        } catch (bytes memory err) {
            _closedRefused(err);
        }
    }

    function _closedBurnEveryShare() internal {
        IERC20 lpToken = lpOf(address(pair));
        uint256 parked = lpToken.balanceOf(delegateOwner);
        if (parked != 0) {
            vm.prank(delegateOwner);
            lpToken.transfer(address(this), parked);
        }
        uint256 held = lpToken.balanceOf(address(this));
        if (held == 0) return;
        try pair.burn(held, address(this)) {
            closedLpBurns++;
        } catch (bytes memory err) {
            _closedRefused(err);
        }
    }

    function _closedRefused(bytes memory err) internal {
        _acceptTypedRevert(err);
        closedExitRefused = true;
    }

    function _closedNothingIsLeftOwed() internal view returns (bool nothing_) {
        nothing_ = _closedSideIsEmpty(pair.ledger0()) && _closedSideIsEmpty(pair.ledger1());
    }

    function _closedSideIsEmpty(Ledger memory l) internal pure returns (bool empty_) {
        empty_ = l.totalBorrowed == 0 && l.scaledBorrow == 0 && l.collateralBalance == 0 && l.orderBalance == 0
            && l.supplyBalance == 0 && l.fillClaimsOwed == 0 && l.lentOrderTotal == 0 && l.lentCollatTotal == 0
            && l.totalSupplyShares == l.reserveShares;
    }

    function _closedLiquidations() internal view returns (uint256 liquidations_) {
        uint256 count = loanTicks.length;
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = loanTicks[i];
            liquidations_ += pairViews.getTickVersion(key.tick, key.isToken0);
        }
    }

    function _closedPriceScale() internal view returns (uint256 priceScale_) {
        (,, priceScale_,,,) = pairViews.getCurveParams();
    }
}

contract ClosedSystemHandler is ClosedSystemActions {
    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1)
        UniPoolPairInvariantHandler(harness, mockToken0, mockToken1)
    { }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
contract UniPoolPairStatefulClosedSystemTest is UniPoolPairStatefulWalk {
    uint256 internal constant FUNDING = 1e33;

    ClosedSystemHandler internal closed;
    uint256 internal sealedSupply0;
    uint256 internal sealedSupply1;

    function setUp() public override {
        super.setUp();
        _register(ClosedSystemActions.windDown.selector, "u");
        token0.mint(address(closed), FUNDING);
        token1.mint(address(closed), FUNDING);
        SealableMintToken(address(token0)).seal();
        SealableMintToken(address(token1)).seal();
        sealedSupply0 = token0.totalSupply();
        sealedSupply1 = token1.totalSupply();
        closed.windDown(0);
    }

    function invariant_noTokenLeavesTheClosedSystem_andNoRoundTripLeavesItsUsersRicher() public view {
        _assertEveryStatefulIdentity();
        _assertTheSystemIsClosed();
        _assertNoRoundLeftTheUsersRicher();
    }

    function afterInvariant() external view override {
        console.log("rounds / incomplete:", closed.closedRounds(), closed.closedRoundsIncomplete());
        console.log("rounds measured on a fixed curve:", closed.closedRoundsMeasured());
        console.log(
            "rounds across a repeg / a liquidation:",
            closed.closedRoundsAcrossARepeg(),
            closed.closedRoundsAcrossALiquidation()
        );
        console.log(
            "pareto gains across a repeg or a liquidation:", closed.closedParetoGainsAcrossARepegOrALiquidation()
        );
        console.log("largest loss of a measured round (token0 value):", closed.closedLargestLossWad());
        console.log(
            "mints ignored after the seal:",
            SealableMintToken(address(token0)).mintsIgnored(),
            SealableMintToken(address(token1)).mintsIgnored()
        );
    }

    function test_seal_afterIt_aMintCreatesNothing() public {
        uint256 ignored = SealableMintToken(address(token0)).mintsIgnored();

        token0.mint(address(this), 1e18);
        token1.mint(address(closed), 1e18);

        assertEq(token0.totalSupply(), sealedSupply0, "token0 was created after the seal");
        assertEq(token1.totalSupply(), sealedSupply1, "token1 was created after the seal");
        assertEq(token0.balanceOf(address(this)), 0, "the mint credited its target");
        assertEq(SealableMintToken(address(token0)).mintsIgnored(), ignored + 1, "the ignored mint is counted");
        _assertTheSystemIsClosed();
    }

    function test_setUp_theBaselineIsTheUsersHoldingsWithEveryPositionClosed() public view {
        (uint256 held0, uint256 held1) = closed.closedHeld();
        assertEq(closed.closedBaselineOf().held0, held0, "the baseline's token0");
        assertEq(closed.closedBaselineOf().held1, held1, "the baseline's token1");
        assertEq(closed.closedBaselineOf().spot, pair.spotWad(), "the baseline is valued at the spot it was taken at");
        assertGt(held0, FUNDING, "the seeded shares were burned into the baseline");
        assertEq(lpOf(address(pair)).balanceOf(address(closed)), 0, "the users start with no share");
        assertEq(closed.closedRounds(), 1, "one wind-down set the baseline");
        assertEq(closed.closedRoundsMeasured(), 0, "nothing was measured against no baseline");
        _assertTheSystemIsClosed();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_windDown_afterSwapsOrdersSupplyLoansAndShares_theUsersHoldLessAtTheBaselineSpot() public {
        _tour();

        closed.windDown(0);

        assertEq(closed.closedRoundsIncomplete(), 0, "an exit was refused");
        assertTrue(_everySideIsEmpty(), "a claim outlived the wind-down");
        assertEq(closed.closedResiduesAfterAWindDown(), 0, "a residue outlived the wind-down");
        assertEq(closed.closedRoundsMeasured(), 1, "the round was not on a fixed curve");
        assertGt(closed.closedLargestLossWad(), 0, "the fees, the interest and the burn fee cost the users nothing");
        _assertNoRoundLeftTheUsersRicher();
        _assertTheSystemIsClosed();
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_windDown_twiceInARow_theSecondMovesNothing() public {
        _tour();
        closed.windDown(0);
        (uint256 held0, uint256 held1) = closed.closedHeld();
        uint256 pair0 = token0.balanceOf(address(pair));
        uint256 pair1 = token1.balanceOf(address(pair));

        closed.windDown(1);

        (uint256 after0, uint256 after1) = closed.closedHeld();
        assertEq(after0, held0, "a second wind-down moved token0");
        assertEq(after1, held1, "a second wind-down moved token1");
        assertEq(token0.balanceOf(address(pair)), pair0, "the pair's token0 moved");
        assertEq(token1.balanceOf(address(pair)), pair1, "the pair's token1 moved");
        assertEq(closed.closedRoundsMeasured(), 2, "both rounds were measured");
        _assertNoRoundLeftTheUsersRicher();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_windDown_afterALiquidation_isNotMeasuredAndIsCountedApart() public {
        closed.openLoan(false, 200_001e18, 40);
        closed.crashPastTheLowestLoan(false);
        closed.liquidateSome(25);
        assertFalse(closed.closedRoundIsOnAFixedCurve(), "the liquidation was not seen");

        closed.windDown(0);

        assertEq(closed.closedRoundsMeasured(), 0, "a round across a liquidation was measured");
        assertEq(
            closed.closedRoundsAcrossALiquidation() + closed.closedRoundsIncomplete(),
            1,
            "the round is counted apart, or left open by a refused exit"
        );
        _assertTheSystemIsClosed();
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_theSystemStaysClosedAndNoRoundLeavesTheUsersRicher() public {
        _walk(21, 96, 16);
        closed.windDown(0);
        _assertAlongTheWalk();
        assertGt(closed.closedRounds(), 1, "the walk never wound down");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_secondSeed_theSystemStaysClosedAndNoRoundLeavesTheUsersRicher() public {
        _walk(22, 96, 16);
        closed.windDown(0);
        _assertAlongTheWalk();
        assertGt(closed.closedRounds(), 1, "the walk never wound down");
    }

    function _genesisTokens() internal override returns (MockERC20 a_, MockERC20 b_) {
        a_ = MockERC20(address(new SealableMintToken("Sealed A", "SLDA", 18)));
        b_ = MockERC20(address(new SealableMintToken("Sealed B", "SLDB", 18)));
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        closed = new ClosedSystemHandler(pair, token0, token1);
        handler_ = closed;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory base = super._handlerSelectors();
        selectors_ = new bytes4[](base.length + 2);
        for (uint256 i; i < base.length; ++i) {
            selectors_[i] = base[i];
        }
        selectors_[base.length] = ClosedSystemActions.windDown.selector;
        selectors_[base.length + 1] = ClosedSystemActions.windDown.selector;
    }

    function _assertAlongTheWalk() internal override {
        _assertEveryStatefulIdentity();
        _assertTheSystemIsClosed();
        _assertNoRoundLeftTheUsersRicher();
    }

    function _tour() internal {
        closed.swapExactIn(true, 30_000e18);
        closed.placeLimitOrder(true, false, 5, 10_000e18);
        closed.placeLimitOrder(false, true, 7, 10_000e18);
        closed.supplyLend(true, 50_000e18);
        closed.supplyLend(false, 50_000e18);
        closed.openLoan(false, 200_001e18, 40);
        closed.openLoan(true, 200_000e18, 40);
        closed.placeLiquidityPosition(0, 1, 10_000e18);
        closed.mintLiquidity(100_000e18);
        closed.warpAndAccrue(1 days);
        closed.swapExactIn(false, 60_000e18);
        closed.transferLoanToDelegate(0);
        closed.warpAndAccrue(1 days);
        closed.swapExactIn(true, 30_000e18);
        assertGt(closed.loansOpened(), 0, "the tour opened no loan");
        assertGt(closed.ordersPlaced(), 0, "the tour placed no order");
        assertEq(closed.lpMints(), 1, "the tour minted no share");
        assertTrue(closed.closedRoundIsOnAFixedCurve(), "the tour moved the price scale or liquidated");
    }

    function _everySideIsEmpty() internal view returns (bool empty_) {
        empty_ = _sideIsEmpty(pair.ledger0()) && _sideIsEmpty(pair.ledger1());
    }

    function _sideIsEmpty(Ledger memory l) internal pure returns (bool empty_) {
        empty_ = l.totalBorrowed == 0 && l.collateralBalance == 0 && l.orderBalance == 0 && l.supplyBalance == 0
            && l.fillClaimsOwed == 0 && l.totalSupplyShares == l.reserveShares;
    }

    function _assertTheSystemIsClosed() internal view {
        assertEq(token0.totalSupply(), sealedSupply0, "token0 was created or destroyed after the seal");
        assertEq(token1.totalSupply(), sealedSupply1, "token1 was created or destroyed after the seal");
        assertEq(_heldByTheKnownHolders(token0), sealedSupply0, "token0 left the closed system");
        assertEq(_heldByTheKnownHolders(token1), sealedSupply1, "token1 left the closed system");
    }

    function _heldByTheKnownHolders(MockERC20 token) internal view returns (uint256 held_) {
        held_ = token.balanceOf(address(pair)) + token.balanceOf(feeCollector) + token.balanceOf(owner)
            + token.balanceOf(lp);
        for (uint256 a; a < 3; ++a) {
            held_ += token.balanceOf(closed.liquidityActor(a));
        }
    }

    function _assertNoRoundLeftTheUsersRicher() internal view {
        if (closed.closedRoundsThatLeftTheUsersRicher() != 0) {
            ClosedGain memory gain = closed.closedFirstGainOf();
            console.log("first round that left the users richer:", gain.round);
            console.log("token0 held before / after:", gain.held0Before, gain.held0After);
            console.log("token1 held before / after:", gain.held1Before, gain.held1After);
            console.log("valued at the spot:", gain.spot);
        }
        assertEq(
            closed.closedRoundsThatLeftTheUsersRicher(),
            0,
            "on a fixed curve with no liquidation, the users wound down with more value than they brought"
        );
        assertEq(closed.closedResiduesAfterAWindDown(), 0, "a claim outlived a wind-down no exit of which was refused");
    }
}
