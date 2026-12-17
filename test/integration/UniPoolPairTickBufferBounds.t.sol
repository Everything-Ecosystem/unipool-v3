// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    ExecBucket,
    LiquidationResult,
    LoanId,
    LoanParams,
    MoveLoanTickParams,
    Order,
    OrderCollectedData,
    PairCreationConfig,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { Vm } from "forge-std/Vm.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairTickBufferBoundsTest is UniPoolPairFillFixture {
    uint128 internal constant AMOUNT = 100e18;

    int16 internal constant LARGEST = type(int16).max;

    uint128 internal constant WALL = 54_757_593_424_621_683_232_095;

    struct ClosedSlot {
        uint256 orderId;
        uint256 pot;
        uint256 reconstruction;
        uint256 reservedBefore;
    }

    function test_setTickBuffer_theLargestBufferSpansTheWholeGrid() public {
        _setLargestBuffer();
        (, int24 minTick, int24 maxTick,) = _views().getTickGrid();
        assertEq(_views().getTickBuffer(), LARGEST, "tick buffer");
        assertLt(int256(maxTick), int256(minTick) - 1 + LARGEST, "no tick of the grid clears the buffer");
    }

    function test_borrow_revertsOnATickABorrowTookBeforeTheLargestBuffer() public {
        (LoanId id,) = _openToken1Loan(borrower, AMOUNT, 30);
        int24 heldTick = _views().getLoan(id).tick;
        _setLargestBuffer();

        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(heldTick, false);
        assertEq(onTick + inRange, 0, "the tick admits nothing");
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(_borrowParams(false, heldTick));
    }

    function testFuzz_borrow_revertsOnEveryTickUnderTheLargestBuffer(int24 tick, bool isToken0) public {
        _setLargestBuffer();
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(_borrowParams(isToken0, tick));
    }

    function testFuzz_getAvailableBorrow_isZeroOnEveryGridTickUnderTheLargestBuffer(int24 tick, bool isToken0) public {
        _setLargestBuffer();
        (, int24 minTick, int24 maxTick,) = _views().getTickGrid();
        tick = int24(bound(tick, minTick, maxTick - 1));
        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(tick, isToken0);
        assertEq(onTick, 0, "tick leg");
        assertEq(inRange, 0, "range leg");
    }

    function test_createPairWithConfig_theLargestBufferRefusesBorrowsFromBirth() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = LARGEST;
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        (IUniPoolPair born,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), _tier(), 2_000_000e18, 1_000_000e18, lp, config
        );
        assertEq(born.getTickBuffer(), LARGEST, "tick buffer");

        (uint256 onTick, uint256 inRange) = born.getAvailableBorrow(200, false);
        assertEq(onTick + inRange, 0, "the tick admits nothing");
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        born.borrow(_borrowParams(false, 200));
    }

    function test_repay_closesALoanUnderTheLargestBuffer() public {
        (LoanId id,) = _openToken1Loan(borrower, AMOUNT, 30);
        _setLargestBuffer();

        token1.mint(borrower, AMOUNT);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: AMOUNT,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        assertFalse(_views().getIsLoanActive(id), "the loan is closed");
        (, uint256 loans1) = LiveLoans.count(_views());
        assertEq(loans1, 0, "no token1 loan is left");
    }

    function test_liquidate_seizesALoanUnderTheLargestBuffer() public {
        (LoanId id,) = _openToken1Loan(borrower, AMOUNT, 30);
        _setLargestBuffer();

        LiquidationResult memory result = _crashAndLiquidate();

        assertGe(result.liquidatedTicks1, 1, "the loan's tick liquidated");
        assertGe(result.totalPositions1, 1, "the loan liquidated");
        assertFalse(_views().getIsLoanActive(id), "the loan is gone");
    }

    function test_moveLoanTick_upStillTakesALoanUnderTheLargestBuffer() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, AMOUNT, 30);
        int24 heldTick = _views().getLoan(id).tick;
        _setLargestBuffer();

        vm.prank(borrower);
        uint128 moved = pair.moveLoanTick(_moveParams(id, heldTick + 5));

        assertEq(_views().getLoan(id).tick, heldTick + 5, "the loan rests at the higher tick");
        assertGe(moved, collateral, "a higher tick releases no collateral");
    }

    function test_moveLoanTick_downIsRefusedUnderTheLargestBuffer() public {
        (LoanId id,) = _openToken1Loan(borrower, AMOUNT, 30);
        int24 heldTick = _views().getLoan(id).tick;
        _setLargestBuffer();

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.moveLoanTick(_moveParams(id, heldTick - 5));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _setLargestBuffer() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        factory.setTickBuffer(LARGEST, pairs);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _borrowParams(bool isToken0, int24 tick) internal view returns (BorrowParams memory params_) {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: AMOUNT, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _moveParams(LoanId id, int24 tick) internal pure returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: id, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
    }

    function test_collectOrder_lastClaimantIsPaidItsClaimAndTheFloorResidueGoesToTheSurplus() public {
        ClosedSlot memory slot = _fillAndCloseSoleMakerWall();

        vm.prank(maker);
        vm.recordLogs();
        pair.collectOrder(slot.orderId, address(0));
        OrderCollectedData memory d = _collected();

        assertEq(d.collectedOutput, slot.reconstruction, "the sole maker is paid its floored claim, not the residue");
        assertEq(d.fillClaimsOwedAfter, 0, "the residue is released as surplus when the last claimant settles");
        assertEq(pair.getExecBucketDead1AtVersion(_tickOf(slot.orderId), 0).outputOwed, 0, "the closed pot is empty");
        assertEq(d.filledValueSettled, d.collectedOutput, "settled amount == output settled this call");
    }

    function test_cancelOrder_lastClaimantIsPaidItsClaimAndTheFloorResidueGoesToTheSurplus() public {
        ClosedSlot memory slot = _fillAndCloseSoleMakerWall();

        vm.prank(maker);
        vm.recordLogs();
        pair.cancelOrder(slot.orderId, 0, false, address(0));
        OrderCollectedData memory d = _collected();

        assertEq(d.collectedOutput, slot.reconstruction, "the sole maker is paid its floored claim, not the residue");
        assertEq(d.fillClaimsOwedAfter, 0, "the residue is released as surplus when the last claimant settles");
        assertEq(pair.getExecBucketDead1AtVersion(_tickOf(slot.orderId), 0).outputOwed, 0, "the closed pot is empty");
        assertEq(d.filledValueSettled, d.collectedOutput, "settled amount == output settled this call");
    }

    function _tickOf(uint256 orderId) internal view returns (int24) {
        return IUniPoolPair(address(pair)).getOrder(orderId).tick;
    }

    function _fillAndCloseSoleMakerWall() internal returns (ClosedSlot memory slot_) {
        int24 tick = _spotTick() + 1;
        token1.mint(maker, WALL);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (slot_.orderId,) = pair.placeOrderTracked(false, tick, WALL, false, address(0));
        vm.stopPrank();

        _crashToken0In(299_999_000_002_302_290_607_319);
        _crashToken0In(256_237_873_718_817_428_088_220);
        _crashToken0In(265_158_039_149_303_044_424_468);
        _crashToken0In(1_000_000e18);

        assertEq(uint256(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, false)), 1, "slot mass-closed");

        ExecBucket memory b = pair.getExecBucketDead1AtVersion(tick, 0);
        Order memory o = IUniPoolPair(address(pair)).getOrder(slot_.orderId);
        slot_.pot = b.outputOwed;
        slot_.reconstruction = ExecMath._memberAccrual(
            o.inputAmount, o.entryFactor, b.scale - o.entryScale, b.yieldFillAcc - o.yieldAccEntry
        );
        assertGt(slot_.pot, slot_.reconstruction, "the pot carries a down-floor residue");
        slot_.reservedBefore = pair.ledger0().fillClaimsOwed;
        assertEq(slot_.reservedBefore, slot_.pot, "reservation == pot before the settle");
    }

    function _collected() internal returns (OrderCollectedData memory d_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.OrderCollected.selector) {
                d_ = abi.decode(logs[i].data, (OrderCollectedData));
                found++;
            }
        }
        assertEq(found, 1, "one OrderCollected");
    }
}
