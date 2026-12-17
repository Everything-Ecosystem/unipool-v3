// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    BorrowParams,
    Delegation,
    FillTickParams,
    LoanId,
    LoanParams,
    MoveLoanTickParams,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolRouterFixture } from "./UniPoolRouter/utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;

contract LentExitAfterDebtActor is IUniPoolFlashBorrower {
    error LentExitAfterDebtActorFlashUnpaid(uint256 held, uint256 owed);

    enum Route {
        UNLEND,
        OWN_SWAP,
        OWN_FILL,
        CANCEL,
        CANCEL_FOR_CASH,
        REPAY_LENT_COLLATERAL,
        REPAY_LENT_COLLATERAL_FOR_CASH,
        UNLEND_COLLATERAL
    }

    struct Plan {
        uint128 lent;
        int24 borrowTick;
        uint128 borrowAmount;
        int24 orderTick;
        uint128 swapIn;
        int24 collateralLoanTick;
        uint128 collateralLoanAmount;
    }

    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN0;
    address internal immutable SINK;

    Plan internal _plan;

    constructor(IUniPoolPair pair, address sink) {
        PAIR = pair;
        SINK = sink;
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        TOKEN0 = token0;
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function plan(Plan calldata next) external {
        _plan = next;
    }

    function run(Route route) public {
        Plan memory p = _plan;
        if (route == Route.UNLEND) {
            (uint128 shares,) = PAIR.lendAssets(true, p.lent, address(0));
            _borrowToken0(p);
            PAIR.unlendShares(true, shares, address(0));
        } else if (route == Route.OWN_SWAP) {
            PAIR.placeOrder(true, p.orderTick, p.lent, true, address(this));
            _borrowToken0(p);
            PAIR.swap(
                SwapParams({ amountIn: p.swapIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
            );
        } else if (route == Route.OWN_FILL) {
            PAIR.placeOrder(true, p.orderTick, p.lent, true, address(this));
            _borrowToken0(p);
            PAIR.fillTick(
                FillTickParams({
                    isToken0Out: true, tick: p.orderTick, amountIn: p.swapIn, amountOut: 0, to: address(this)
                })
            );
        } else if (route == Route.CANCEL || route == Route.CANCEL_FOR_CASH) {
            (uint256 orderId,, bytes memory batch) = PAIR.placeOrder(true, p.orderTick, p.lent, true, address(this));
            _borrowToken0(p);
            PAIR.cancelOrder(orderId, 0, route == Route.CANCEL_FOR_CASH, address(this), batch);
        } else {
            (LoanId loanId, bytes memory batch) = _borrowOnLentCollateral(p);
            _borrowToken0(p);
            if (route == Route.UNLEND_COLLATERAL) batch = PAIR.unlendCollateral(loanId, batch);
            PAIR.repay(
                RepayParams({
                    loanId: loanId,
                    amount: p.collateralLoanAmount,
                    to: address(this),
                    deadline: uint40(block.timestamp),
                    requireCash: route == Route.REPAY_LENT_COLLATERAL_FOR_CASH,
                    callbackData: ""
                }),
                batch
            );
        }
    }

    function runFlashedByMint(Route route) external {
        run(route);
        uint256 held = TOKEN0.balanceOf(address(this));
        if (held < _plan.lent) revert LentExitAfterDebtActorFlashUnpaid({ held: held, owed: _plan.lent });
        TOKEN0.transfer(SINK, _plan.lent);
    }

    function runFlashedByPair(Route route) external {
        PAIR.flashLoan(address(TOKEN0), _plan.lent, abi.encode(route));
    }

    function onUniPoolFlashLoan(address, uint256 amount, uint256, bytes calldata data) external {
        run(abi.decode(data, (Route)));
        uint256 held = TOKEN0.balanceOf(address(this));
        if (held < amount) revert LentExitAfterDebtActorFlashUnpaid({ held: held, owed: amount });
    }

    function _borrowToken0(Plan memory p) internal {
        PAIR.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: p.borrowAmount, liquidationTick: p.borrowTick, maxCollateralIn: type(uint128).max
                }),
                owner: address(this),
                to: SINK,
                callbackData: ""
            })
        );
    }

    function _borrowOnLentCollateral(Plan memory p) internal returns (LoanId loanId_, bytes memory batch_) {
        (loanId_,, batch_) = PAIR.borrow(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: p.collateralLoanAmount, liquidationTick: p.collateralLoanTick, maxCollateralIn: p.lent
                }),
                owner: address(this),
                to: address(this),
                callbackData: ""
            })
        );
        batch_ = PAIR.lendCollateral(loanId_, batch_);
    }
}

abstract contract UniPoolPairLentExitAfterDebtFixture is UniPoolRouterFixture {
    uint128 internal constant COLLATERAL = 50_000_000e18;

    address internal lender = address(0x1E1D);

    function setUp() public virtual override {
        super.setUp();
        _fund(lender);
        _fund(borrower);
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _fund(address who) internal {
        token0.mint(who, COLLATERAL);
        token1.mint(who, COLLATERAL);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _tick0(IUniPoolPair p, int24 margin) internal returns (int24 tick_) {
        p.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        tick_ = p.calcTickAtPrice((r1 * 1e18) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true)
            + p.getTickBuffer() + margin;
    }

    function _tick1(IUniPoolPair p, int24 margin) internal returns (int24 tick_) {
        p.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        tick_ = p.calcTickAtPrice((r0 * 1e18) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true)
            + p.getTickBuffer() + margin;
    }

    function _token0Borrow(address owner, uint128 amount, int24 tick) internal pure returns (BorrowParams memory) {
        return BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: owner,
            to: owner,
            callbackData: ""
        });
    }

    function _token1Borrow(address owner, uint128 amount, int24 tick) internal pure returns (BorrowParams memory) {
        return BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: owner,
            to: owner,
            callbackData: ""
        });
    }

    function _tickBelowTheSpot(IUniPoolPair p, int24 ticks) internal view returns (int24 tick_) {
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        (, uint256 priceSell) = p.getPriceBand();
        tick_ = TickMath._calcTickAtPrice(priceSell, TickMath.Rounding.Down, TickMath._buildGrid(lnBase, rangeSize))
            - ticks;
    }

    function _tickAboveTheSpot(IUniPoolPair p, int24 ticks) internal view returns (int24 tick_) {
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        (uint256 priceBuy,) = p.getPriceBand();
        tick_ =
            TickMath._calcTickAtPrice(priceBuy, TickMath.Rounding.Up, TickMath._buildGrid(lnBase, rangeSize)) + ticks;
    }

    function _assertNotShort(IUniPoolPair p) internal view {
        (IERC20 t0, IERC20 t1) = p.getTokens();
        _assertPairNotShort(p, t0, true, "token0");
        _assertPairNotShort(p, t1, false, "token1");
    }
}

abstract contract UniPoolPairLentExitAfterDebtTest is UniPoolPairLentExitAfterDebtFixture {
    uint128 internal constant LENT = 200_000e18;
    uint128 internal constant LOAN = 1000e18;
    uint128 internal constant LOAN_FEE_CUSHION = 10e18;
    uint128 internal constant LENT_ORDER = 20_000e18;
    int24 internal constant ORDER_DISTANCE = 1;

    address internal sink = address(0x5111C);
    LentExitAfterDebtActor internal actor;

    function setUp() public virtual override {
        super.setUp();
        actor = new LentExitAfterDebtActor(_p(), sink);
        token1.mint(address(actor), COLLATERAL);
    }

    function test_unlendShares_afterLendingAndABorrowInAnExternalFlash_reverts() public {
        _assertRefused(LentExitAfterDebtActor.Route.UNLEND, false);
    }

    function test_unlendShares_afterABorrowOnlyTheFlashFundedLendAdmitted_reverts() public {
        int24 tick = _tick0(_p(), 40);
        uint256 curveOnly = _maxBorrow(tick);
        uint256 snapshot = vm.snapshotState();
        _lendAs(lender, LENT);
        uint128 scaled = uint128(_maxBorrow(tick));
        vm.revertToStateAndDelete(snapshot);
        assertGt(scaled, curveOnly, "only the lend admits the loan");
        actor.plan(
            LentExitAfterDebtActor.Plan({
                lent: LENT,
                borrowTick: tick,
                borrowAmount: scaled,
                orderTick: 0,
                swapIn: 0,
                collateralLoanTick: 0,
                collateralLoanAmount: 0
            })
        );

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        actor.runFlashedByPair(LentExitAfterDebtActor.Route.UNLEND);

        assertEq(_p().getTotalBorrowed0(), 0, "no loan stayed open");
        _assertNotShort(_p());
    }

    function test_unlendShares_afterLendingAndABorrowInThePairsFlash_reverts() public {
        _assertRefused(LentExitAfterDebtActor.Route.UNLEND, true);
    }

    function test_swap_throughTheSwappersOwnLentOrderAfterABorrow_leavesTheOrderResting() public {
        uint128 lent = _plan(LentExitAfterDebtActor.Route.OWN_SWAP);
        token0.mint(address(actor), lent);
        (,,, uint128 lentBefore,,) = _p().getSideLedger(true);

        actor.run(LentExitAfterDebtActor.Route.OWN_SWAP);

        (,,, uint128 lentAfter,,) = _p().getSideLedger(true);
        assertEq(lentAfter, lentBefore + lent, "the lent order rests whole");
        assertGt(token0.balanceOf(address(actor)), 0, "the curve served the swap");
        _assertNotShort(_p());
    }

    function test_swap_throughTheSwappersOwnLentOrderAfterABorrow_fillsItAtZeroLendBorrowBps() public {
        factory.setLendBorrowBps(0, _pairs());
        uint128 lent = _plan(LentExitAfterDebtActor.Route.OWN_SWAP);
        token0.mint(address(actor), lent);
        (,,, uint128 lentBefore,,) = _p().getSideLedger(true);

        actor.run(LentExitAfterDebtActor.Route.OWN_SWAP);

        (,,, uint128 lentAfter,,) = _p().getSideLedger(true);
        assertLt(lentAfter, lentBefore + lent, "the lent order filled");
        _assertNotShort(_p());
    }

    function test_fillTick_ofTheFillersOwnLentOrderAfterABorrowInAnExternalFlash_fillsNothing() public {
        _assertNothingFilled(false);
    }

    function test_fillTick_ofTheFillersOwnLentOrderAfterABorrowInThePairsFlash_fillsNothing() public {
        _assertNothingFilled(true);
    }

    function test_cancelOrder_ofALentOrderAfterABorrow_leavesAnExternalFlashUnpaid() public {
        _assertUnpaid(LentExitAfterDebtActor.Route.CANCEL, false);
    }

    function test_cancelOrder_ofALentOrderAfterABorrow_leavesThePairsFlashUnpaid() public {
        _assertUnpaid(LentExitAfterDebtActor.Route.CANCEL, true);
    }

    function test_cancelOrder_ofALentOrderAfterABorrow_reHomesOntoTheMakersSupplyPosition() public {
        token0.mint(address(actor), _plan(LentExitAfterDebtActor.Route.CANCEL));
        (,, uint128 supplyBefore, uint128 lentBefore,,) = _p().getSideLedger(true);

        actor.run(LentExitAfterDebtActor.Route.CANCEL);

        (uint128 raw, uint128 shares,) = _p().getSupplyPosition(address(actor), true);
        (,, uint128 supplyAfter, uint128 lentAfter,,) = _p().getSideLedger(true);
        assertGt(shares, 0, "the order's shares moved to the maker's position");
        assertEq(supplyAfter - supplyBefore, raw, "the side's supply holds the re-homed principal");
        assertEq(lentAfter, lentBefore, "the order left the book");
        assertEq(token0.balanceOf(address(actor)), 0, "no cash left the pair");
        _assertNotShort(_p());
    }

    function test_cancelOrder_requiringCashOfALentOrderAfterABorrow_reverts() public {
        _assertRefused(LentExitAfterDebtActor.Route.CANCEL_FOR_CASH, false);
    }

    function test_repay_ofALentCollateralLoanAfterABorrow_leavesAnExternalFlashUnpaid() public {
        _assertUnpaid(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL, false);
    }

    function test_repay_ofALentCollateralLoanAfterABorrow_leavesThePairsFlashUnpaid() public {
        _assertUnpaid(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL, true);
    }

    function test_repay_ofALentCollateralLoanAfterABorrow_reHomesOntoTheRecipientsSupplyPosition() public {
        uint128 lent = _plan(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL);
        token0.mint(address(actor), lent);
        (,, uint128 supplyBefore,,,) = _p().getSideLedger(true);

        actor.run(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL);

        (uint128 raw, uint128 shares,) = _p().getSupplyPosition(address(actor), true);
        (,, uint128 supplyAfter,, uint128 lentCollatAfter,) = _p().getSideLedger(true);
        assertGt(shares, 0, "the collateral's shares moved to the recipient's position");
        assertEq(supplyAfter - supplyBefore, raw, "the side's supply holds the re-homed principal");
        assertEq(lentCollatAfter, 0, "the collateral left the lent bucket");
        assertLt(token0.balanceOf(address(actor)), lent, "the collateral came back as shares, not cash");
        _assertNotShort(_p());
    }

    function test_repay_requiringCashOfALentCollateralLoanAfterABorrow_reverts() public {
        _assertRefused(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL_FOR_CASH, false);
    }

    function test_unlendCollateral_afterABorrowInAnExternalFlash_reverts() public {
        _assertRefused(LentExitAfterDebtActor.Route.UNLEND_COLLATERAL, false);
    }

    function test_unlendCollateral_afterABorrowInThePairsFlash_reverts() public {
        _assertRefused(LentExitAfterDebtActor.Route.UNLEND_COLLATERAL, true);
    }

    function test_unlendShares_afterLendingAndABorrowInAnExternalFlash_passesAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.UNLEND, false);
    }

    function test_unlendShares_afterLendingAndABorrowInThePairsFlash_passesAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.UNLEND, true);
    }

    function test_fillTick_ofTheFillersOwnLentOrderInAnExternalFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.OWN_FILL, false);
    }

    function test_fillTick_ofTheFillersOwnLentOrderInThePairsFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.OWN_FILL, true);
    }

    function test_cancelOrder_ofALentOrderInAnExternalFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.CANCEL, false);
    }

    function test_cancelOrder_ofALentOrderInThePairsFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.CANCEL, true);
    }

    function test_cancelOrder_requiringCashInAnExternalFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.CANCEL_FOR_CASH, false);
    }

    function test_repay_ofALentCollateralLoanInAnExternalFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL, false);
    }

    function test_repay_ofALentCollateralLoanInThePairsFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL, true);
    }

    function test_repay_requiringCashOfALentCollateralLoanInAnExternalFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL_FOR_CASH, false);
    }

    function test_unlendCollateral_inAnExternalFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.UNLEND_COLLATERAL, false);
    }

    function test_unlendCollateral_inThePairsFlash_repaysItAtZeroLendBorrowBps() public {
        _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route.UNLEND_COLLATERAL, true);
    }

    function test_borrow_afterAnUnlendInTheSameTransaction_passes() public {
        (uint128 shares,) = _lendAs(lender, LENT);
        vm.prank(lender);
        _p().unlendShares(true, shares, lender);

        _borrowAs(borrower, LOAN);

        assertEq(_p().getTotalBorrowed0(), LOAN, "the loan booked after the exit");
        assertEq(token0.balanceOf(lender), COLLATERAL, "the lender was paid in full");
        _assertNotShort(_p());
    }

    function test_borrow_theMaxTheLendScaledInTheSameTransaction_passesAndTheLenderStays() public {
        int24 tick = _tick0(_p(), 40);
        uint256 curveOnly = _maxBorrow(tick);
        (uint128 shares,) = _lendAs(lender, LENT);
        uint128 max = uint128(_maxBorrow(tick));
        assertGt(max, curveOnly, "the lend widened the tick and its range");

        vm.prank(borrower);
        _p().borrowTracked(_token0Borrow(borrower, max, tick));

        (, uint128 held,) = _p().getSupplyPosition(lender, true);
        assertEq(held, shares, "the lender stays");
        assertEq(_p().getTotalBorrowed0(), max, "the max is booked");
        _assertNotShort(_p());
    }

    function test_swap_fillsAnotherMakersLentOrderInATransactionWithoutDebt() public {
        uint128 lent = _lentOrder();
        uint128 swapIn = _swapInThroughTheWall(lent, true);
        int24 orderTick = _tickBelowTheSpot(_p(), ORDER_DISTANCE);
        vm.prank(lender);
        _p().placeOrder(true, orderTick, lent, true, lender);
        (,,, uint128 lentBefore,,) = _p().getSideLedger(true);

        _swapToken1In(borrower, swapIn);

        (,,, uint128 lentAfter,,) = _p().getSideLedger(true);
        assertLt(lentAfter, lentBefore, "the lent order filled");
        _assertNotShort(_p());
    }

    function test_swap_fillsANonLentOrderAfterABorrow() public {
        uint128 lent = _lentOrder();
        uint128 swapIn = _swapInThroughTheWall(lent, false);
        int24 orderTick = _tickBelowTheSpot(_p(), ORDER_DISTANCE);
        vm.prank(lender);
        _p().placeOrder(true, orderTick, lent, false, lender);
        (uint128 ordersBefore,,,,,) = _p().getSideLedger(true);

        _borrowAs(borrower, LOAN);
        _swapToken1In(borrower, swapIn);

        (uint128 ordersAfter,,,,,) = _p().getSideLedger(true);
        assertLt(ordersAfter, ordersBefore, "the non-lent order filled after the borrow");
        _assertNotShort(_p());
    }

    function test_unlendShares_onAnotherPairAfterABorrow_passes() public {
        (IERC20 otherToken0,) = pairBC.getTokens();
        bool token1First = address(otherToken0) == address(token1);
        vm.startPrank(lender);
        token1.approve(address(pairBC), type(uint256).max);
        (uint128 shares,) = pairBC.lendAssets(token1First, LENT, lender);
        vm.stopPrank();
        uint256 heldBefore = token1.balanceOf(lender);

        _borrowAs(borrower, LOAN);
        vm.prank(lender);
        pairBC.unlendShares(token1First, shares, lender);

        assertEq(token1.balanceOf(lender), heldBefore + LENT, "the other pair paid the lender");
        _assertNotShort(_p());
        _assertNotShort(pairBC);
    }

    function test_unlendShares_afterABorrowOfTheOtherToken_passes() public {
        (uint128 shares,) = _lendAs(lender, LENT);
        _token1LoanAs(borrower);

        vm.prank(lender);
        _p().unlendShares(true, shares, lender);

        assertEq(token0.balanceOf(lender), COLLATERAL, "the lender was paid in full");
        _assertNotShort(_p());
    }

    function test_unlendShares_afterABorrowOfItsTokenThenOneOfTheOther_reverts() public {
        (uint128 shares,) = _lendAs(lender, LENT);
        _borrowAs(borrower, LOAN);
        _token1LoanAs(borrower);

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().unlendShares(true, shares, lender);
        _assertNotShort(_p());
    }

    function test_swap_fillsALentOrderOfTheOtherTokenAfterABorrow() public {
        uint128 lent = _lentOrderOf(false);
        uint128 swapIn = _swapInThroughTheWallOf(lent, true, false);
        int24 orderTick = _tickAboveTheSpot(_p(), ORDER_DISTANCE);
        vm.prank(lender);
        _p().placeOrder(false, orderTick, lent, true, lender);
        (,,, uint128 lentBefore,,) = _p().getSideLedger(false);

        _borrowAs(borrower, LOAN);
        vm.prank(borrower);
        _p().swap(SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: false, to: borrower, callBackData: "" }));

        (,,, uint128 lentAfter,,) = _p().getSideLedger(false);
        assertLt(lentAfter, lentBefore, "the other token's lent order filled after the borrow");
        _assertNotShort(_p());
    }

    function test_getMaxUnlendShares_andItsTwinsReadZeroAfterABorrowInTheSameTransaction() public {
        (uint128 shares,) = _lendAs(lender, LENT);
        (address supplyToken0,) = _p().getSupplyTokens();
        assertEq(_p().getMaxUnlendShares(lender, true), shares, "the whole position before the borrow");
        assertGt(_p().getMaxUnlendAssets(lender, true), 0, "assets before the borrow");
        assertGt(_p().getLentExitCapacity(true), 0, "capacity before the borrow");
        assertEq(IERC4626(supplyToken0).maxRedeem(lender), shares, "the satellite before the borrow");

        _borrowAs(borrower, LOAN);

        assertEq(_p().getMaxUnlendShares(lender, true), 0, "no share exits after the borrow");
        assertEq(_p().getMaxUnlendAssets(lender, true), 0, "no asset exits after the borrow");
        assertEq(_p().getLentExitCapacity(true), 0, "no lent capacity exits after the borrow");
        assertEq(IERC4626(supplyToken0).maxRedeem(lender), 0, "the satellite quotes no redeem");
        assertEq(IERC4626(supplyToken0).maxWithdraw(lender), 0, "the satellite quotes no withdraw");
        _assertNotShort(_p());
    }

    function test_getMaxUnlendShares_isUnmovedByABorrowAtZeroLendBorrowBps() public {
        factory.setLendBorrowBps(0, _pairs());
        (uint128 shares,) = _lendAs(lender, LENT);

        _borrowAs(borrower, LOAN);

        assertEq(_p().getMaxUnlendShares(lender, true), shares, "the whole position after the borrow");
        assertGt(_p().getLentExitCapacity(true), 0, "lent capacity after the borrow");
        _assertNotShort(_p());
    }

    function test_unlendShares_afterABorrowRefusesBeforeSizingTheExit() public {
        (uint128 shares,) = _lendAs(lender, LENT);
        _borrowAs(borrower, LOAN);

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().unlendShares(true, shares + 1, lender);
        _assertNotShort(_p());
    }

    function test_unlendAssets_afterABorrowRefusesBeforeSizingTheExit() public {
        _lendAs(lender, LENT);
        _borrowAs(borrower, LOAN);

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().unlendAssets(true, type(uint128).max, lender);
        _assertNotShort(_p());
    }

    function test_supplyTokenRedeemAndWithdraw_afterABorrow_revert() public {
        (uint128 shares,) = _lendAs(lender, LENT);
        (address supplyToken0,) = _p().getSupplyTokens();
        _borrowAs(borrower, LOAN);

        vm.startPrank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        IERC4626(supplyToken0).redeem(shares, lender, lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        IERC4626(supplyToken0).withdraw(LENT / 2, lender, lender);
        vm.stopPrank();
        _assertNotShort(_p());
    }

    function test_executeFor_unlendSharesAfterABorrow_reverts() public {
        (uint128 shares,) = _lendAs(lender, LENT);
        _borrowAs(borrower, LOAN);
        Action memory unlend =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_SHARES), data: abi.encode(true, shares, lender) });

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().executeFor(lender, _delegation(unlend), "", new bytes[](0));
        _assertNotShort(_p());
    }

    function test_unlendCollateral_afterABorrowOfTheCollateralToken_reverts() public {
        LoanId loanId = _lentCollateralLoanAs(borrower);
        _borrowAs(lender, LOAN);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().unlendCollateral(loanId, LoanBook.batchOf(address(pair), loanId));
        _assertNotShort(_p());
    }

    function test_executeFor_unlendCollateralAfterABorrowOfTheCollateralToken_reverts() public {
        LoanId loanId = _lentCollateralLoanAs(borrower);
        _borrowAs(lender, LOAN);
        Action memory unlend =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(loanId) });
        bytes[] memory batches = new bytes[](1);
        batches[0] = LoanBook.batchOf(address(pair), loanId);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().executeFor(borrower, _delegation(unlend), "", batches);
        _assertNotShort(_p());
    }

    function test_unlendCollateral_afterOpeningItsOwnLoanOfTheOtherToken_passes() public {
        LoanId loanId = _lentCollateralLoanAs(borrower);

        vm.prank(borrower);
        LoanBook.unlendCollateral(_p(), loanId);

        assertFalse(_p().getLoan(loanId).isLent, "the collateral left the lent bucket");
        _assertNotShort(_p());
    }

    function _assertRefused(LentExitAfterDebtActor.Route route, bool byPair) internal {
        uint128 lent = _plan(route);
        uint256 borrowedBefore = _p().getTotalBorrowed0();
        if (!byPair) token0.mint(address(actor), lent);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        if (byPair) actor.runFlashedByPair(route);
        else actor.runFlashedByMint(route);

        assertEq(_p().getTotalBorrowed0(), borrowedBefore, "no loan stayed open");
        _assertNotShort(_p());
    }

    function _assertNothingFilled(bool byPair) internal {
        uint128 lent = _plan(LentExitAfterDebtActor.Route.OWN_FILL);
        if (!byPair) token0.mint(address(actor), lent);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        if (byPair) actor.runFlashedByPair(LentExitAfterDebtActor.Route.OWN_FILL);
        else actor.runFlashedByMint(LentExitAfterDebtActor.Route.OWN_FILL);

        _assertNotShort(_p());
    }

    function _assertUnpaid(LentExitAfterDebtActor.Route route, bool byPair) internal {
        uint128 lent = _plan(route);
        uint256 borrowedBefore = _p().getTotalBorrowed0();
        if (!byPair) token0.mint(address(actor), lent);

        vm.expectPartialRevert(LentExitAfterDebtActor.LentExitAfterDebtActorFlashUnpaid.selector);
        if (byPair) actor.runFlashedByPair(route);
        else actor.runFlashedByMint(route);

        assertEq(_p().getTotalBorrowed0(), borrowedBefore, "no loan stayed open");
        _assertNotShort(_p());
    }

    function _assertOpenAtZeroLendBorrowBps(LentExitAfterDebtActor.Route route, bool byPair) internal {
        factory.setLendBorrowBps(0, _pairs());
        uint128 lent = _plan(route);
        if (!byPair) token0.mint(address(actor), lent);

        if (byPair) actor.runFlashedByPair(route);
        else actor.runFlashedByMint(route);

        if (!byPair) assertEq(token0.balanceOf(sink), LOAN + lent, "the external flash was repaid");
        else assertEq(token0.balanceOf(sink), LOAN, "the pair's flash was repaid");
        _assertNotShort(_p());
    }

    function _plan(LentExitAfterDebtActor.Route route) internal returns (uint128 lent_) {
        bool ordered = route == LentExitAfterDebtActor.Route.OWN_SWAP || route == LentExitAfterDebtActor.Route.OWN_FILL
            || route == LentExitAfterDebtActor.Route.CANCEL || route == LentExitAfterDebtActor.Route.CANCEL_FOR_CASH;
        lent_ = ordered ? _lentOrder() : LENT;
        if (route >= LentExitAfterDebtActor.Route.REPAY_LENT_COLLATERAL) token0.mint(address(actor), LOAN_FEE_CUSHION);
        uint128 swapIn = route == LentExitAfterDebtActor.Route.OWN_SWAP
            ? _swapInThroughTheWall(lent_, true)
            : uint128(token1.balanceOf(address(actor)) / 2);
        actor.plan(
            LentExitAfterDebtActor.Plan({
                lent: lent_,
                borrowTick: _tick0(_p(), 40),
                borrowAmount: LOAN,
                orderTick: _tickBelowTheSpot(_p(), ORDER_DISTANCE),
                swapIn: swapIn,
                collateralLoanTick: _tick1(_p(), 40),
                collateralLoanAmount: _collateralLoanAmount()
            })
        );
    }

    function _lentOrder() internal view returns (uint128 lent_) {
        lent_ = _lentOrderOf(true);
    }

    function _lentOrderOf(bool inputIsToken0) internal view returns (uint128 lent_) {
        int24 tick = inputIsToken0 ? _tickBelowTheSpot(_p(), ORDER_DISTANCE) : _tickAboveTheSpot(_p(), ORDER_DISTANCE);
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, inputIsToken0);
        lent_ = uint128(FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), LENT_ORDER));
    }

    function _swapInThroughTheWall(uint128 order, bool isLent) internal returns (uint128 amountIn_) {
        amountIn_ = _swapInThroughTheWallOf(order, isLent, true);
    }

    function _swapInThroughTheWallOf(uint128 order, bool isLent, bool inputIsToken0)
        internal
        returns (uint128 amountIn_)
    {
        uint256 snapshot = vm.snapshotState();
        int24 orderTick =
            inputIsToken0 ? _tickBelowTheSpot(_p(), ORDER_DISTANCE) : _tickAboveTheSpot(_p(), ORDER_DISTANCE);
        vm.prank(lender);
        _p().placeOrder(inputIsToken0, orderTick, order, isLent, lender);
        amountIn_ = order;
        (, uint256 wallOut,,) = _p().quoteAmountOut(inputIsToken0, amountIn_);
        while (wallOut < order) {
            amountIn_ *= 2;
            (, wallOut,,) = _p().quoteAmountOut(inputIsToken0, amountIn_);
        }
        vm.revertToStateAndDelete(snapshot);
    }

    function _swapToken1In(address who, uint128 amountIn) internal {
        vm.prank(who);
        _p().swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: who, callBackData: "" }));
    }

    function _lendAs(address who, uint128 amount) internal returns (uint128 shares_, uint128 booked_) {
        vm.prank(who);
        (shares_, booked_) = _p().lendAssets(true, amount, who);
    }

    function _borrowAs(address who, uint128 amount) internal returns (LoanId loanId_) {
        BorrowParams memory params = _token0Borrow(who, amount, _tick0(_p(), 40));
        vm.prank(who);
        (loanId_,) = _p().borrowTracked(params);
    }

    function _token1LoanAs(address who) internal returns (LoanId loanId_) {
        BorrowParams memory params = _token1Borrow(who, _collateralLoanAmount(), _tick1(_p(), 40));
        vm.prank(who);
        (loanId_,) = _p().borrowTracked(params);
    }

    function _lentCollateralLoanAs(address who) internal returns (LoanId loanId_) {
        loanId_ = _token1LoanAs(who);
        vm.prank(who);
        LoanBook.lendCollateral(_p(), loanId_);
    }

    function _maxBorrow(int24 tick) internal view returns (uint256 max_) {
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, true);
        max_ = FixedPointMathLib.min(onTick, inRange);
    }

    function _collateralLoanAmount() internal returns (uint128 amount_) {
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(_tick1(_p(), 40), false);
        amount_ = uint128(FixedPointMathLib.min(onTick, inRange) / 2);
    }

    function _delegation(Action memory action) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] = action;
        delegation_ = Delegation({
            actions: actions, executor: address(0), nonce: 0, deadline: uint40(vm.getBlockTimestamp()), reusable: false
        });
    }
}

contract UniPoolPairLentExitAfterDebtTransactionBoundaryTest is UniPoolPairLentExitAfterDebtFixture {
    uint128 internal constant LENT = 200_000e18;

    uint128 internal constant LOAN = 1000e18;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendShares_inATransactionOfItsOwnAfterABorrowOfTheSameBlock_passes() public {
        uint256 blockBefore = vm.getBlockNumber();
        vm.prank(lender);
        (uint128 shares,) = _p().lendAssets(true, LENT, lender);
        BorrowParams memory params = _token0Borrow(borrower, LOAN, _tick0(_p(), 40));
        vm.prank(borrower);
        _p().borrowTracked(params);

        vm.prank(lender);
        _p().unlendShares(true, shares, lender);

        assertEq(vm.getBlockNumber(), blockBefore, "all the transactions are in one block");
        assertEq(token0.balanceOf(lender), COLLATERAL, "the lender was paid in full");
        assertEq(_p().getTotalBorrowed0(), LOAN, "the loan stays open");
        _assertNotShort(_p());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_executeFor_unlendSharesAfterMovingALoanOfItsToken_reverts() public {
        vm.prank(borrower);
        (uint128 shares,) = _p().lendAssets(true, LENT, borrower);
        LoanId loanId = _openLoan();
        Action[] memory actions = new Action[](2);
        actions[0] = _move(loanId, _tick0(_p(), 45));
        actions[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_SHARES), data: abi.encode(true, shares, borrower)
        });

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        _p().executeFor(borrower, _delegation(actions), "", _batchOf(loanId));

        (, uint128 held,) = _p().getSupplyPosition(borrower, true);
        assertEq(held, shares, "the supply stays");
        _assertNotShort(_p());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_executeFor_unlendSharesOfTheOtherTokenAfterMovingALoan_passes() public {
        vm.prank(borrower);
        (uint128 shares,) = _p().lendAssets(false, LENT, borrower);
        LoanId loanId = _openLoan();
        int24 destination = _tick0(_p(), 45);
        Action[] memory actions = new Action[](2);
        actions[0] = _move(loanId, destination);
        actions[1] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_SHARES), data: abi.encode(false, shares, borrower)
        });

        vm.prank(borrower);
        _p().executeFor(borrower, _delegation(actions), "", _batchOf(loanId));

        (, uint128 held,) = _p().getSupplyPosition(borrower, false);
        assertEq(_p().getTickData0(destination, 0).amount, LOAN, "the loan moved");
        assertEq(held, 0, "the other token's supply left");
        _assertNotShort(_p());
    }

    function _openLoan() internal returns (LoanId loanId_) {
        BorrowParams memory params = _token0Borrow(borrower, LOAN, _tick0(_p(), 40));
        vm.prank(borrower);
        (loanId_,) = _p().borrowTracked(params);
    }

    function _move(LoanId loanId, int24 destination) internal pure returns (Action memory action_) {
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: loanId, tick: destination, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        action_ = Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) });
    }

    function _batchOf(LoanId loanId) internal view returns (bytes[] memory batches_) {
        batches_ = new bytes[](1);
        batches_[0] = LoanBook.batchOf(address(pair), loanId);
    }

    function _delegation(Action[] memory actions) internal view returns (Delegation memory delegation_) {
        delegation_ = Delegation({
            actions: actions, executor: address(0), nonce: 0, deadline: uint40(vm.getBlockTimestamp()), reusable: false
        });
    }
}

/// forge-config: default.isolate = false
contract UniPoolPairLentExitAfterDebtCurveModelTest is UniPoolPairLentExitAfterDebtTest { }
