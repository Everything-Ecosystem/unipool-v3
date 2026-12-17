// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { stdError } from "forge-std/StdError.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderValue,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import {
    BucketKey,
    LoanTickKey,
    UniPoolPairInvariantHandler,
    UniPoolPairStatefulInvariantsBase
} from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

error FlashNestedShortfall();
error FlashNestedCovered();

interface IFlashNestedOracle {
    function checkEveryIdentityAfterAFlash() external view;
}

struct FlashNestedPlan {
    uint8 mode;
    uint8 steps;
    bool settle;
    uint8[3] doors;
    uint256[3] seeds;
}

struct FlashNestedFrame {
    MockERC20 token;
    uint256 amount;
    uint256 parked0;
    uint256 parked1;
    bytes32 stateBefore;
    bytes32 allowancesBefore;
}

struct FlashNestedRun {
    address token;
    uint256 amount;
    uint256 fee;
    uint256 calls;
    uint256 spent;
    uint256 heldAtEnd;
    uint256 pairAtEnd;
    bytes32 restAtEnd;
    uint256 refusals;
    uint256 lentExitRefusals;
    uint256 liquidatedTicks;
    bool[2] debtBooked;
    uint8[] ran;
    uint8[] refused;
    uint8[] cashShort;
    uint256[] placedOrders;
    uint256[] touchedOrders;
    LoanId[] openedLoans;
    LoanId[] touchedLoans;
    BucketKey[] buckets;
    LoanTickKey[] loanTicks;
}

abstract contract FlashNestedActions is UniPoolPairInvariantHandler, IUniPoolFlashBorrower {
    using FixedPointMathLib for uint256;
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    uint8 public constant FLASH_DOOR_SWAP_FOR_TOKEN0 = 0;
    uint8 public constant FLASH_DOOR_SWAP_FOR_TOKEN1 = 1;
    uint8 public constant FLASH_DOOR_REPAY = 2;
    uint8 public constant FLASH_DOOR_CANCEL = 3;
    uint8 public constant FLASH_DOOR_COLLECT = 4;
    uint8 public constant FLASH_DOOR_UNLEND = 5;
    uint8 public constant FLASH_DOOR_CLOSE_LIQUIDITY = 6;
    uint8 public constant FLASH_DOOR_BORROW = 7;
    uint8 public constant FLASH_DOOR_LEND = 8;
    uint8 public constant FLASH_DOOR_PLACE_ORDER = 9;
    uint8 public constant FLASH_DOOR_LIQUIDATE = 10;
    uint8 public constant FLASH_DOORS = 11;

    uint256 public constant FLASH_WORKING_BALANCE = 1000e18;
    uint256 public constant FLASH_MIN_PRINCIPAL = 10 * FLASH_WORKING_BALANCE;
    uint256 internal constant FLASH_VAULT_FLOAT = 1024 * FLASH_WORKING_BALANCE;
    address public constant FLASH_VAULT = address(0xF1A54);

    uint8 internal constant FLASH_MODE_PLAIN = 0;
    uint8 internal constant FLASH_MODE_NESTED = 1;
    uint8 internal constant FLASH_MODE_SHORTFALL_PROBE = 2;
    uint8 internal constant FLASH_MODE_NESTED_FLASH = 3;
    uint8 internal constant FLASH_MODE_SURPLUS_SKIM = 4;
    uint8 internal constant FLASH_MODE_LOCKED_OUT = 5;

    FlashNestedRun internal _flashRun;
    IFlashNestedOracle internal _flashOracle;
    bytes32 internal _flashGatesBefore;

    uint256 public flashesRepaid;
    uint256 public flashesRefused;
    uint256 public flashesRepaidFromProceeds;
    mapping(uint8 => uint256) public flashDoorRuns;
    mapping(uint8 => uint256) public flashDoorRefusals;
    mapping(uint8 => uint256) public flashDoorCashShorts;
    uint256 public flashNestedLiquidatedTicks;
    uint256 public flashLentExitRefusals;
    uint256 public flashNestedFlashRefusals;
    uint256 public flashSurplusSkimRefusals;
    uint256 public flashFollowUpFlashes;
    uint256 public flashFollowUpSwaps;
    uint256 public flashFollowUpSkims;
    bytes public flashLastRefusal;
    bytes32 public flashLastFingerprint;
    bytes32 public flashLastBackingViews;

    function flashWithNestedActions(
        bool flashToken0,
        uint256 amountSeed,
        uint8 steps,
        bool settle,
        uint8[3] calldata doors,
        uint256[3] calldata seeds
    ) external {
        MockERC20 token = flashToken0 ? token0 : token1;
        uint256 amount = _flashPrincipal(token, amountSeed);
        if (amount == 0) return;
        FlashNestedPlan memory plan = FlashNestedPlan({
            mode: FLASH_MODE_NESTED, steps: uint8(1 + steps % 3), settle: settle, doors: doors, seeds: seeds
        });
        FlashNestedFrame memory frame = _flashOpen(token, amount);
        try pair.flashLoan(address(token), amount, abi.encode(plan)) {
            _flashSettleRepaid(frame);
            _flashCountRepaid();
        } catch (bytes memory err) {
            _flashSettleUnrepaid(frame, plan, err);
        }
        _flashClose(frame, seeds[0]);
        _snap();
    }

    function flashRefusesANestedFlash(bool flashToken0, uint256 amountSeed) external {
        MockERC20 token = flashToken0 ? token0 : token1;
        uint256 amount = _flashPrincipal(token, amountSeed);
        if (amount == 0) return;
        FlashNestedFrame memory frame = _flashOpen(token, amount);
        pair.flashLoan(address(token), amount, abi.encode(_flashPlan(FLASH_MODE_NESTED_FLASH, 0)));
        _flashSettleRepaid(frame);
        assertEq(_flashRun.refusals, 2, "a nested flash of each token was not attempted");
        flashNestedFlashRefusals += 2;
        _flashClose(frame, amountSeed);
        _snap();
    }

    function flashRefusesTheSurplusSkim(bool flashToken0, bool skimToken0, uint256 amountSeed) external {
        MockERC20 token = flashToken0 ? token0 : token1;
        uint256 amount = _flashPrincipal(token, amountSeed);
        if (amount == 0) return;
        FlashNestedFrame memory frame = _flashOpen(token, amount);
        pair.flashLoan(address(token), amount, abi.encode(_flashPlan(FLASH_MODE_SURPLUS_SKIM, skimToken0 ? 0 : 1)));
        _flashSettleRepaid(frame);
        assertEq(_flashRun.refusals, 1, "the surplus skim was not attempted");
        flashSurplusSkimRefusals++;
        _flashClose(frame, amountSeed);
        _snap();
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata data) external {
        assertEq(msg.sender, address(pair), "a stranger called the flash callback");
        FlashNestedPlan memory plan = abi.decode(data, (FlashNestedPlan));
        if (plan.mode == FLASH_MODE_LOCKED_OUT) return;
        FlashNestedRun storage run = _flashRun;
        assertEq(token, run.token, "the callback names another token than the one flashed");
        assertEq(amount, run.amount, "the callback names another amount than the one flashed");
        run.calls++;
        run.fee = fee;
        if (plan.mode == FLASH_MODE_PLAIN) return;
        assertEq(
            MockERC20(token).balanceOf(address(this)),
            FLASH_WORKING_BALANCE + amount,
            "the principal did not reach the caller"
        );
        assertEq(_flashGates(), _flashGatesBefore, "the principal out moved a payout base or the fronting ceiling");
        if (plan.mode == FLASH_MODE_NESTED_FLASH) {
            _flashExpectNestedFlashRefused(token);
        } else if (plan.mode == FLASH_MODE_SURPLUS_SKIM) {
            _flashExpectSurplusSkimRefused(plan.seeds[0] == 0);
        } else {
            for (uint256 i; i < plan.steps; ++i) {
                _flashStep(plan.doors[i] % FLASH_DOORS, plan.seeds[i]);
            }
            if (plan.settle) _flashSwapProceedsBack(MockERC20(token), amount + fee);
        }
        run.heldAtEnd = MockERC20(token).balanceOf(address(this));
        run.pairAtEnd = MockERC20(token).balanceOf(address(pair));
        run.restAtEnd = _flashRestOf(MockERC20(token));
        if (plan.mode == FLASH_MODE_SHORTFALL_PROBE) {
            if (run.heldAtEnd < amount + fee) revert FlashNestedShortfall();
            revert FlashNestedCovered();
        }
    }

    function flashNestedDoor(uint8 door, uint256 seed) external returns (bool ran_) {
        assertEq(msg.sender, address(this), "a nested door is the handler's own step");
        if (door == FLASH_DOOR_SWAP_FOR_TOKEN0) return _flashSwap(true, seed);
        if (door == FLASH_DOOR_SWAP_FOR_TOKEN1) return _flashSwap(false, seed);
        if (door == FLASH_DOOR_REPAY) return _flashRepay(seed);
        if (door == FLASH_DOOR_CANCEL) return _flashCancel(seed);
        if (door == FLASH_DOOR_COLLECT) return _flashCollect(seed);
        if (door == FLASH_DOOR_UNLEND) return _flashUnlend(seed);
        if (door == FLASH_DOOR_CLOSE_LIQUIDITY) return _flashCloseLiquidity(seed);
        if (door == FLASH_DOOR_BORROW) return _flashBorrow(seed);
        if (door == FLASH_DOOR_LEND) return _flashLend(seed);
        if (door == FLASH_DOOR_PLACE_ORDER) return _flashPlaceOrder(seed);
        return _flashLiquidate(seed);
    }

    function flashStateFingerprint() public view returns (bytes32 fingerprint_) {
        fingerprint_ = keccak256(
            abi.encode(
                pair.ledger0(),
                pair.ledger1(),
                token0.balanceOf(address(pair)),
                token1.balanceOf(address(pair)),
                vm.getBlockTimestamp()
            )
        );
    }

    function flashBackingViews() public view returns (bytes32 views_) {
        views_ = keccak256(
            abi.encode(
                pair.fillPayoutBase(true),
                pair.fillPayoutBase(false),
                pair.flipOrderEscrowBase(true),
                pair.flipOrderEscrowBase(false),
                pair.committedEscrowExitBase(true),
                pair.committedEscrowExitBase(false)
            )
        );
    }

    function _initFlashNested(IFlashNestedOracle oracle) internal {
        _flashOracle = oracle;
        token0.mint(FLASH_VAULT, FLASH_VAULT_FLOAT);
        token1.mint(FLASH_VAULT, FLASH_VAULT_FLOAT);
    }

    function _flashOpen(MockERC20 token, uint256 amount) internal returns (FlashNestedFrame memory frame_) {
        frame_.token = token;
        frame_.amount = amount;
        frame_.parked0 = _flashPark(token0);
        frame_.parked1 = _flashPark(token1);
        frame_.stateBefore = flashStateFingerprint();
        frame_.allowancesBefore = _flashAllowances();
        _flashGatesBefore = _flashGates();
        _flashArm(token, amount);
    }

    function _flashArm(MockERC20 token, uint256 amount) internal {
        delete _flashRun;
        _flashRun.token = address(token);
        _flashRun.amount = amount;
    }

    function _flashPark(MockERC20 token) internal returns (uint256 parked_) {
        uint256 held = token.balanceOf(address(this));
        if (held > FLASH_WORKING_BALANCE) {
            parked_ = held - FLASH_WORKING_BALANCE;
            token.transfer(FLASH_VAULT, parked_);
        } else if (held < FLASH_WORKING_BALANCE) {
            vm.prank(FLASH_VAULT);
            token.transfer(address(this), FLASH_WORKING_BALANCE - held);
        }
    }

    function _flashUnpark(MockERC20 token, uint256 parked) internal {
        vm.prank(FLASH_VAULT);
        token.transfer(address(this), parked);
    }

    function _flashSettleRepaid(FlashNestedFrame memory frame) internal {
        FlashNestedRun storage run = _flashRun;
        uint256 owed = frame.amount + run.fee;
        assertEq(run.calls, 1, "the flash did not call its borrower exactly once");
        assertEq(run.fee, 0, "a flash charged a fee");
        assertEq(
            pairViews.flashFee(address(frame.token), frame.amount), run.fee, "the callback's fee is not the quoted one"
        );
        assertEq(
            frame.token.balanceOf(address(pair)),
            run.pairAtEnd + owed,
            "the pair did not pull back exactly the principal and the fee"
        );
        assertEq(
            frame.token.balanceOf(address(this)),
            run.heldAtEnd - owed,
            "the borrower did not pay exactly the principal and the fee"
        );
        assertEq(_flashRestOf(frame.token), run.restAtEnd, "the closing pull moved a ledger or the other token");
        assertEq(_flashAllowances(), frame.allowancesBefore, "a repaid flash left an allowance behind");
        if (run.ran.length == 0) {
            assertEq(flashStateFingerprint(), frame.stateBefore, "a flash with no nested action moved the pair");
        }
        _flashApplyGhosts();
        _flashCheckIdentities();
    }

    function _flashCountRepaid() internal virtual {
        FlashNestedRun storage run = _flashRun;
        flashesRepaid++;
        if (run.spent + run.fee > FLASH_WORKING_BALANCE) flashesRepaidFromProceeds++;
        for (uint256 i; i < run.ran.length; ++i) {
            flashDoorRuns[run.ran[i]]++;
        }
        for (uint256 i; i < run.refused.length; ++i) {
            flashDoorRefusals[run.refused[i]]++;
        }
        for (uint256 i; i < run.cashShort.length; ++i) {
            flashDoorCashShorts[run.cashShort[i]]++;
        }
        flashNestedLiquidatedTicks += run.liquidatedTicks;
        flashLentExitRefusals += run.lentExitRefusals;
    }

    function _flashSettleUnrepaid(FlashNestedFrame memory frame, FlashNestedPlan memory plan, bytes memory err)
        internal
    {
        if (keccak256(err) != keccak256(stdError.arithmeticError)) _flashRethrow(err);
        plan.mode = FLASH_MODE_SHORTFALL_PROBE;
        try pair.flashLoan(address(frame.token), frame.amount, abi.encode(plan)) {
            assertTrue(false, "the shortfall probe was repaid");
        } catch (bytes memory probe) {
            if (bytes4(probe) != FlashNestedShortfall.selector) _flashRethrow(err);
        }
        flashesRefused++;
        flashLastRefusal = err;
        assertEq(_flashRun.calls, 0, "an unrepaid flash kept what its callback wrote");
        assertEq(flashStateFingerprint(), frame.stateBefore, "an unrepaid flash moved the pair");
        assertEq(
            token0.balanceOf(address(this)), FLASH_WORKING_BALANCE, "an unrepaid flash moved the borrower's token0"
        );
        assertEq(
            token1.balanceOf(address(this)), FLASH_WORKING_BALANCE, "an unrepaid flash moved the borrower's token1"
        );
        assertEq(_flashAllowances(), frame.allowancesBefore, "an unrepaid flash left an allowance behind");
        _flashCheckIdentities();
    }

    function _flashClose(FlashNestedFrame memory frame, uint256 seed) internal {
        _flashExpectNoPrincipalOnRecord();
        _flashFollowUp(token0);
        _flashFollowUp(token1);
        _flashFollowUpSwap(seed);
        assertEq(_flashAllowances(), frame.allowancesBefore, "the follow-ups of a flash left an allowance behind");
        _flashUnpark(token0, frame.parked0);
        _flashUnpark(token1, frame.parked1);
        flashLastFingerprint = flashStateFingerprint();
        flashLastBackingViews = flashBackingViews();
    }

    function _flashExpectNoPrincipalOnRecord() internal {
        vm.prank(address(pairViews.getFactory()));
        try pair.skimSurplus(true, address(this), 0) {
            flashFollowUpSkims++;
        } catch (bytes memory err) {
            assertTrue(
                bytes4(err) != IUniPoolPairCore.UniPoolPairSurplusDuringFlash.selector,
                "the outstanding-flash record outlived its flash"
            );
            if (bytes4(err) != IUniPoolPairCore.UniPoolPairLiquidationParked.selector) _flashRethrow(err);
        }
    }

    function _flashFollowUp(MockERC20 token) internal {
        uint256 amount = FixedPointMathLib.min(pairViews.maxFlashLoan(address(token)), FLASH_MIN_PRINCIPAL);
        _flashArm(token, amount);
        pair.flashLoan(address(token), amount, abi.encode(_flashPlan(FLASH_MODE_PLAIN, 0)));
        assertEq(_flashRun.calls, 1, "a sequential flash did not reach its borrower");
        flashFollowUpFlashes++;
    }

    function _flashFollowUpSwap(uint256 seed) internal {
        bool isToken0Out = seed & 1 == 0;
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        uint256 amountIn = FixedPointMathLib.min(tokenIn.balanceOf(address(this)), FLASH_WORKING_BALANCE / 10);
        if (amountIn < 1e9) return;
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        ) {
            flashFollowUpSwaps++;
        } catch (bytes memory err) {
            _flashFollowUpRefusal(err);
        }
    }

    function _flashFollowUpRefusal(bytes memory err) internal virtual {
        if (!_flashIsDesignedRefusal(FLASH_DOOR_SWAP_FOR_TOKEN0, bytes4(err))) _flashRethrow(err);
    }

    function _flashExpectNestedFlashRefused(address flashed) internal {
        address other = flashed == address(token0) ? address(token1) : address(token0);
        bytes memory lockedOut = abi.encode(_flashPlan(FLASH_MODE_LOCKED_OUT, 0));
        _flashExpectRefusal(
            abi.encodeCall(IUniPoolPairCore.flashLoan, (flashed, 1, lockedOut)),
            IUniPoolPairCore.UniPoolPairFlashNested.selector
        );
        _flashExpectRefusal(
            abi.encodeCall(IUniPoolPairCore.flashLoan, (other, 1, lockedOut)),
            IUniPoolPairCore.UniPoolPairFlashNested.selector
        );
        _flashRun.refusals += 2;
    }

    function _flashExpectSurplusSkimRefused(bool skimToken0) internal {
        address factory = address(pairViews.getFactory());
        bytes memory skim = abi.encodeCall(IUniPoolPairCore.skimSurplus, (skimToken0, address(this), type(uint256).max));
        vm.prank(factory);
        _flashExpectRefusal(skim, IUniPoolPairCore.UniPoolPairSurplusDuringFlash.selector);
        _flashRun.refusals++;
    }

    function _flashExpectRefusal(bytes memory callData, bytes4 expected) internal {
        (bool opened, bytes memory err) = address(pair).call(callData);
        assertFalse(opened, "a locked door opened inside the flash callback");
        assertEq(err, abi.encodeWithSelector(expected), "a locked door was refused with another error");
    }

    function _flashStep(uint8 door, uint256 seed) internal {
        FlashNestedRun storage run = _flashRun;
        MockERC20 flashed = MockERC20(run.token);
        uint256 held = flashed.balanceOf(address(this));
        try this.flashNestedDoor(door, seed) returns (bool ran) {
            if (!ran) return;
            run.ran.push(door);
            _flashNoteTheDebtFreeSides();
            uint256 left = flashed.balanceOf(address(this));
            if (left < held) run.spent += held - left;
        } catch (bytes memory err) {
            _flashNestedRefusal(door, seed, err);
        }
    }

    function _flashNoteTheDebtFreeSides() internal {
        if (pair.ledger0().totalBorrowed == 0) lastTotalBorrowed0 = 0;
        if (pair.ledger1().totalBorrowed == 0) lastTotalBorrowed1 = 0;
    }

    function _flashSwapProceedsBack(MockERC20 flashed, uint256 owed) internal {
        if (flashed.balanceOf(address(this)) >= owed) return;
        _flashStep(flashed == token0 ? FLASH_DOOR_SWAP_FOR_TOKEN0 : FLASH_DOOR_SWAP_FOR_TOKEN1, 1);
    }

    function _flashNestedRefusal(uint8 door, uint256 seed, bytes memory err) internal virtual {
        if (_flashIsDesignedRefusal(door, bytes4(err))) _flashRun.refused.push(door);
        else if (_flashPairLackedTheCash(door, seed, err)) _flashRun.cashShort.push(door);
        else _flashRethrow(err);
    }

    function _flashPairLackedTheCash(uint8 door, uint256 seed, bytes memory err) internal returns (bool lacked_) {
        if (keccak256(err) != keccak256(stdError.arithmeticError)) return false;
        address flashed = _flashRun.token;
        uint256 cash = MockERC20(flashed).balanceOf(address(pair));
        vm.startStateDiffRecording();
        (bool ran,) = address(this).call(abi.encodeCall(this.flashNestedDoor, (door, seed)));
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertFalse(ran, "a refused nested door went through on its replay");
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory access = accesses[i];
            if (access.kind != VmSafe.AccountAccessKind.Call) continue;
            if (access.account != flashed || access.accessor != address(pair)) continue;
            bytes4 selector = bytes4(access.data);
            if (selector == MockERC20.transfer.selector) {
                uint256 paid = _flashWord(access.data, 1);
                if (paid > cash) return true;
                cash -= paid;
            } else if (selector == MockERC20.transferFrom.selector) {
                if (address(uint160(_flashWord(access.data, 1))) == address(pair)) cash += _flashWord(access.data, 2);
            }
        }
    }

    function _flashSwap(bool isToken0Out, uint256 seed) internal returns (bool ran_) {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        uint256 amountIn = _flashSpend(isToken0Out ? token1 : token0, seed, 1e9, (isToken0Out ? r1 : r0) / 3);
        if (amountIn == 0) return false;
        pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        );
        return true;
    }

    function _flashRepay(uint256 seed) internal returns (bool ran_) {
        (bool found, LoanId loanId, LoanInfo memory loan) = _flashPickLoan(seed >> 160);
        if (!found) return false;
        uint128 amount = _flashRepayable(loan, seed);
        if (amount == 0) return false;
        RepayParams memory params = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
        (,, bytes memory batch) = pair.repay(params, LoanBook.batchOf(address(pair), loanId));
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        _flashTouchLoan(loanId);
        return true;
    }

    function _flashCancel(uint256 seed) internal returns (bool ran_) {
        (bool found, uint256 orderId) = _flashPickOrder(seed >> 160, false);
        if (!found) return false;
        uint256 slice =
            seed & 3 == 0 ? 0 : _bound(uint128(seed >> 2), 1, uint256(pairViews.getOrder(orderId).inputAmount) + 1);
        (, bytes memory batch) =
            pair.cancelOrder(orderId, slice, false, address(0), OrderBook.batchOf(address(pair), orderId));
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        _flashTouchOrder(orderId);
        return true;
    }

    function _flashCollect(uint256 seed) internal returns (bool ran_) {
        (bool found, uint256 orderId) = _flashPickOrder(seed >> 160, true);
        if (!found) (found, orderId) = _flashPickOrder(seed >> 160, false);
        if (!found) return false;
        (,, bytes memory batch) = pair.collectOrder(orderId, address(0), OrderBook.batchOf(address(pair), orderId));
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        _flashTouchOrder(orderId);
        return true;
    }

    function _flashUnlend(uint256 seed) internal returns (bool ran_) {
        bool isToken0 = (seed >> 160) & 1 == 0;
        (, uint128 held,) = pairViews.getSupplyPosition(address(this), isToken0);
        if (held == 0) {
            isToken0 = !isToken0;
            (, held,) = pairViews.getSupplyPosition(address(this), isToken0);
        }
        if (held == 0) return false;
        uint128 shares = uint128(_bound(uint128(seed >> 2), 1, held));
        if (_flashRun.debtBooked[isToken0 ? 0 : 1] && pairViews.getLendBorrowBps() != 0) {
            _flashExpectRefusal(
                abi.encodeCall(IUniPoolPairCore.unlendShares, (isToken0, shares, address(0))),
                IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector
            );
            _flashRun.lentExitRefusals++;
            return false;
        }
        pair.unlendShares(isToken0, shares, address(0));
        return true;
    }

    function _flashCloseLiquidity(uint256 seed) internal returns (bool ran_) {
        uint256 count = liquidityCells.length;
        for (uint256 i; i < count; ++i) {
            int24 tick = liquidityCells[((seed >> 160) % count + i) % count];
            uint256 live = liveLiquidityShares(address(this), tick);
            if (live == 0) continue;
            uint256 least = FixedPointMathLib.min(WAD, WAD / live + 1);
            pair.closeLiquidity(tick, seed & 3 == 0 ? WAD : _bound(uint128(seed >> 2), least, WAD), address(0));
            return true;
        }
    }

    function _flashBorrow(uint256 seed) internal returns (bool ran_) {
        bool isToken0 = (seed >> 160) & 1 == 0;
        (bool inDomain, int24 liqTick) = loanTick(isToken0, seed >> 161);
        if (!inDomain) return false;
        uint256 collateral = (isToken0 ? token1 : token0).balanceOf(address(this));
        uint256 cap = _flashBorrowable(isToken0, liqTick, collateral);
        (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
        uint256 least = isToken0 ? min0 : min1;
        if (cap < least) return false;
        LoanParams memory loan = LoanParams({
            amountOut: uint128(_bound(uint128(seed >> 2), least, cap)),
            liquidationTick: liqTick,
            maxCollateralIn: uint128(collateral)
        });
        return _flashBorrowAt(isToken0, loan);
    }

    function _flashBorrowAt(bool isToken0, LoanParams memory loan) internal returns (bool ran_) {
        (LoanId loanId,, bytes memory batch) = pair.borrow(
            BorrowParams({
                isToken0: isToken0, loanParams: loan, owner: address(this), to: address(this), callbackData: ""
            })
        );
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        _flashRun.debtBooked[isToken0 ? 0 : 1] = true;
        _flashRun.openedLoans.push(loanId);
        _flashRun.touchedLoans.push(loanId);
        _flashRun.loanTicks
            .push(
                LoanTickKey({
                    isToken0: isToken0,
                    tick: loan.liquidationTick,
                    version: pairViews.getTickVersion(loan.liquidationTick, isToken0)
                })
            );
        return true;
    }

    function _flashLend(uint256 seed) internal returns (bool ran_) {
        bool isToken0 = (seed >> 160) & 1 == 0;
        uint256 amount = _flashSpend(isToken0 ? token0 : token1, seed, 1e12, 100_000e18);
        if (amount == 0) return false;
        pair.lendAssets(isToken0, uint128(amount), address(0));
        return true;
    }

    function _flashPlaceOrder(uint256 seed) internal returns (bool ran_) {
        bool inputIsToken0 = (seed >> 160) & 1 == 0;
        (bool priced, int24 spotTick) = _trySpotTick();
        if (!priced) return false;
        int256 offset = int256(_bound(seed >> 162, 1, 60));
        int256 tickWide = inputIsToken0 ? int256(spotTick) - offset : int256(spotTick) + offset;
        if (tickWide <= TickMath._minTick(grid) || tickWide >= TickMath._maxTick(grid)) return false;
        return _flashPlaceOrderAt(inputIsToken0, (seed >> 161) & 1 == 0, int24(tickWide), seed);
    }

    function _flashPlaceOrderAt(bool inputIsToken0, bool wantsLent, int24 tick, uint256 seed)
        internal
        returns (bool ran_)
    {
        uint128 amount = _flashOrderInput(inputIsToken0, wantsLent, tick, seed);
        if (amount == 0) return false;
        (uint256 orderId,, bytes memory batch) = pair.placeOrder(inputIsToken0, tick, amount, wantsLent, address(0));
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        _flashRun.placedOrders.push(orderId);
        _flashRun.touchedOrders.push(orderId);
        uint232 version = wantsLent
            ? pairViews.getExecTickVersion(tick, inputIsToken0)
            : pairViews.getExecTickVersionDead(tick, inputIsToken0);
        _flashRun.buckets
            .push(BucketKey({ inputIsToken0: inputIsToken0, isLent: wantsLent, tick: tick, version: version }));
        return true;
    }

    function _flashOrderInput(bool inputIsToken0, bool wantsLent, int24 tick, uint256 seed)
        internal
        view
        returns (uint128 amount_)
    {
        (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
        uint256 least = inputIsToken0 ? min0 : min1;
        amount_ = uint128(_flashSpend(inputIsToken0 ? token0 : token1, seed, least, 100_000e18));
        if (wantsLent) amount_ = _withinLentCapacity(tick, inputIsToken0, amount_);
        if (amount_ < least) return 0;
    }

    function _flashLiquidate(uint256 seed) internal returns (bool ran_) {
        LiquidationResult memory result = pairViews.liquidate(_bound(uint128(seed >> 2), 1, 25));
        _flashRun.liquidatedTicks += result.liquidatedTicks0 + result.liquidatedTicks1;
        return true;
    }

    function _flashApplyGhosts() internal {
        FlashNestedRun storage run = _flashRun;
        for (uint256 i; i < run.placedOrders.length; ++i) {
            orderLists.add(address(this), run.placedOrders[i]);
        }
        for (uint256 i; i < run.touchedOrders.length; ++i) {
            orderLists.sync(pairViews, address(this), run.touchedOrders[i]);
        }
        for (uint256 i; i < run.openedLoans.length; ++i) {
            loanLists.add(address(this), run.openedLoans[i]);
        }
        for (uint256 i; i < run.touchedLoans.length; ++i) {
            loanLists.sync(pairViews, address(this), run.touchedLoans[i]);
        }
        for (uint256 i; i < run.buckets.length; ++i) {
            _recordBucket(run.buckets[i]);
        }
        for (uint256 i; i < run.loanTicks.length; ++i) {
            _recordLoanTick(run.loanTicks[i]);
        }
    }

    function _flashTouchOrder(uint256 orderId) internal {
        uint256[] storage touched = _flashRun.touchedOrders;
        for (uint256 i; i < touched.length; ++i) {
            if (touched[i] == orderId) return;
        }
        touched.push(orderId);
    }

    function _flashTouchLoan(LoanId loanId) internal {
        LoanId[] storage touched = _flashRun.touchedLoans;
        for (uint256 i; i < touched.length; ++i) {
            if (LoanId.unwrap(touched[i]) == LoanId.unwrap(loanId)) return;
        }
        touched.push(loanId);
    }

    function _flashCheckIdentities() internal view {
        if (address(_flashOracle) != address(0)) _flashOracle.checkEveryIdentityAfterAFlash();
    }

    function _flashPrincipal(MockERC20 token, uint256 seed) internal view returns (uint256 amount_) {
        uint256 most = pairViews.maxFlashLoan(address(token));
        if (most < FLASH_MIN_PRINCIPAL) return 0;
        uint256 tier = seed & 3;
        if (tier == 3) return most;
        uint256 cap = tier == 2 ? most : FixedPointMathLib.min(most, 10 * FLASH_MIN_PRINCIPAL);
        amount_ = _bound(seed >> 2, FLASH_MIN_PRINCIPAL, cap);
    }

    function _flashSpend(MockERC20 token, uint256 seed, uint256 floor, uint256 ceiling)
        internal
        view
        returns (uint256 amount_)
    {
        uint256 held = token.balanceOf(address(this));
        uint256 most = FixedPointMathLib.min(held, ceiling);
        if (most < floor) return 0;
        uint256 mode = seed & 3;
        if (mode == 1 && held >= FLASH_WORKING_BALANCE + floor) {
            return FixedPointMathLib.min(held - FLASH_WORKING_BALANCE, most);
        }
        if (mode == 0) most = FixedPointMathLib.max(floor, FixedPointMathLib.min(most, FLASH_WORKING_BALANCE / 2));
        if (mode == 2) most = FixedPointMathLib.max(floor, FixedPointMathLib.min(most, 5 * FLASH_WORKING_BALANCE));
        amount_ = _bound(uint128(seed >> 2), floor, most);
    }

    function _flashRepayable(LoanInfo memory loan, uint256 seed) internal view returns (uint128 amount_) {
        amount_ = seed & 3 == 0 ? loan.amount : uint128(_bound(uint128(seed >> 2), 1, loan.amount));
        uint256 held = (loan.isToken0 ? token0 : token1).balanceOf(address(this));
        uint256 owed = _flashOwedFor(loan, amount_);
        if (owed <= held) return amount_;
        amount_ = uint128(uint256(amount_).fullMulDiv(held, owed) * 999 / 1000);
        if (amount_ == 0 || _flashOwedFor(loan, amount_) > held) return 0;
    }

    function _flashOwedFor(LoanInfo memory loan, uint128 amount) internal view returns (uint256 owed_) {
        uint256 multiplier = loan.isToken0
            ? pairViews.previewInterestMultiplier0(vm.getBlockTimestamp())
            : pairViews.previewInterestMultiplier1(vm.getBlockTimestamp());
        owed_ = Repay._calcAmountToRepay(uint256(loan.scaledDebt).fullMulDiv(amount, loan.amount), multiplier) + 2;
    }

    function _flashBorrowable(bool isToken0, int24 liqTick, uint256 collateral) internal view returns (uint256 cap_) {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        uint256 worth = isToken0 ? collateral.fullMulDiv(r0, r1) : collateral.fullMulDiv(r1, r0);
        (uint256 onTick, uint256 inRange) = pairViews.getAvailableBorrow(liqTick, isToken0);
        cap_ = FixedPointMathLib.min(worth / 2, FixedPointMathLib.min(onTick, inRange));
    }

    function _flashPickOrder(uint256 pick, bool withOutput) internal view returns (bool found_, uint256 orderId_) {
        uint256 held = orderLists.count(address(this));
        uint256 count = held + _flashRun.placedOrders.length;
        for (uint256 i; i < count; ++i) {
            uint256 index = (pick % count + i) % count;
            uint256 orderId = index < held ? orderLists.at(address(this), index) : _flashRun.placedOrders[index - held];
            if (pairViews.getOrder(orderId).owner != address(this)) continue;
            if (!withOutput) return (true, orderId);
            OrderValue memory value = pairViews.getOrderValue(orderId);
            if (value.fixedOutput + value.yieldOutput != 0) return (true, orderId);
        }
    }

    function _flashPickLoan(uint256 pick) internal view returns (bool found_, LoanId loanId_, LoanInfo memory loan_) {
        uint256 held = loanLists.count(address(this));
        uint256 count = held + _flashRun.openedLoans.length;
        for (uint256 i; i < count; ++i) {
            uint256 index = (pick % count + i) % count;
            loanId_ = index < held ? loanLists.at(address(this), index) : _flashRun.openedLoans[index - held];
            loan_ = pairViews.getLoan(loanId_);
            if (loan_.owner == address(this) && loan_.amount > 0 && pairViews.getIsLoanActive(loanId_)) {
                return (true, loanId_, loan_);
            }
        }
    }

    function _flashRestOf(MockERC20 flashed) internal view returns (bytes32 rest_) {
        MockERC20 other = flashed == token0 ? token1 : token0;
        rest_ = keccak256(
            abi.encode(pair.ledger0(), pair.ledger1(), other.balanceOf(address(pair)), other.balanceOf(address(this)))
        );
    }

    function _flashGates() internal view returns (bytes32 gates_) {
        gates_ =
            keccak256(abi.encode(flashBackingViews(), pair.frontableCeilingOf(true), pair.frontableCeilingOf(false)));
    }

    function _flashAllowances() internal view returns (bytes32 allowances_) {
        allowances_ = keccak256(
            abi.encode(
                token0.allowance(address(this), address(pair)),
                token1.allowance(address(this), address(pair)),
                token0.allowance(address(pair), address(this)),
                token1.allowance(address(pair), address(this))
            )
        );
    }

    function _flashPlan(uint8 mode, uint256 seed) internal pure returns (FlashNestedPlan memory plan_) {
        plan_.mode = mode;
        plan_.seeds[0] = seed;
    }

    function _flashIsDesignedRefusal(uint8 door, bytes4 selector) internal pure returns (bool designed_) {
        if (door == FLASH_DOOR_SWAP_FOR_TOKEN0 || door == FLASH_DOOR_SWAP_FOR_TOKEN1) {
            return selector == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector;
        }
        if (door == FLASH_DOOR_REPAY) {
            return selector == IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector
                || selector == IUniPoolPairCore.UniPoolPairInvalidAmount.selector;
        }
        if (door == FLASH_DOOR_CANCEL) {
            return selector == IUniPoolPairCore.UniPoolPairOrderFilled.selector
                || selector == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                || selector == IUniPoolPairCore.UniPoolPairInvalidAmount.selector;
        }
        if (door == FLASH_DOOR_COLLECT) return selector == IUniPoolPairCore.UniPoolPairNothingToCollect.selector;
        if (door == FLASH_DOOR_PLACE_ORDER) return selector == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector;
        if (door == FLASH_DOOR_BORROW) {
            return selector == IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector;
        }
        if (door == FLASH_DOOR_LEND) return selector == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector;
    }

    function _flashWord(bytes memory data, uint256 index) internal pure returns (uint256 word_) {
        assembly ("memory-safe") {
            word_ := mload(add(add(data, 0x24), mul(index, 0x20)))
        }
    }

    function _flashRethrow(bytes memory err) internal pure {
        assembly ("memory-safe") {
            revert(add(err, 0x20), mload(err))
        }
    }
}

contract FlashNestedHandler is FlashNestedActions {
    constructor(UniPoolPairFillHarness harness, MockERC20 t0, MockERC20 t1, IFlashNestedOracle oracle)
        UniPoolPairInvariantHandler(harness, t0, t1)
    {
        _initFlashNested(oracle);
    }
}

contract UniPoolPairStatefulFlashNestedTest is UniPoolPairStatefulInvariantsBase, IFlashNestedOracle {
    FlashNestedHandler internal _flashHandler;

    function checkEveryIdentityAfterAFlash() external view {
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_flashLoan_runsEachNestedDoorAndIsRepaid() public {
        _arrangeSomethingForEveryDoor();
        uint8[9] memory doors = [0, 1, 2, 3, 5, 6, 8, 9, 10];
        for (uint256 i; i < doors.length; ++i) {
            _flashOnce(doors[i] % 2 == 0, doors[i]);
            assertEq(_flashHandler.flashDoorRuns(doors[i]), 1, string.concat(_doorName(doors[i]), " did not run"));
        }

        assertEq(_flashHandler.flashesRepaid(), 9, "a flash with a nested door was not repaid");
        assertEq(_flashHandler.flashesRefused(), 0, "a flash was left unrepaid");
        assertEq(_flashHandler.flashFollowUpFlashes(), 18, "a second flash did not follow each flash");
        assertEq(_flashHandler.flashFollowUpSwaps(), 9, "a swap did not follow each flash");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_flashLoan_collectsAFilledOrderAndLiquidatesADueTickInsideTheCallback() public {
        _arrangeSomethingForEveryDoor();
        _flashHandler.fillWall(0, 50_000e18);
        _flashOnce(true, _flashHandler.FLASH_DOOR_COLLECT());
        _flashOnce(false, _flashHandler.FLASH_DOOR_COLLECT());
        _flashHandler.crashPastTheLowestLoan(false);
        _flashHandler.warpAndAccrue(1 days);
        _flashOnce(true, _flashHandler.FLASH_DOOR_LIQUIDATE());

        assertEq(_flashHandler.flashDoorRuns(_flashHandler.FLASH_DOOR_COLLECT()), 1, "no filled order was collected");
        assertGe(_flashHandler.flashNestedLiquidatedTicks(), 1, "no due tick was liquidated inside a flash");
        assertEq(_flashHandler.flashesRepaid(), 3, "a flash was not repaid");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_flashLoan_aNestedBorrowThatSpendsThePrincipalLeavesTheFlashUnrepaidAndThePairUntouched() public {
        _arrangeSomethingForEveryDoor();
        _flashOnce(true, _flashHandler.FLASH_DOOR_BORROW());
        _flashOnce(false, _flashHandler.FLASH_DOOR_BORROW());

        assertEq(_flashHandler.flashesRefused(), 1, "the flash whose principal the borrow spent was repaid");
        assertEq(_flashHandler.flashLastRefusal(), stdError.arithmeticError, "the unrepaid flash failed elsewhere");
        assertEq(
            _flashHandler.flashDoorRefusals(_flashHandler.FLASH_DOOR_BORROW()), 1, "the under-collateralised borrow ran"
        );
        assertEq(_flashHandler.flashesRepaid(), 1, "the flash around the refused borrow was not repaid");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_flashLoan_aLoanRepaidInFullThenABorrowInsideOneFlash_opensOnAResetMultiplier() public {
        _flashHandler.openLoan(true, 3000e18 + 1, 40);
        _flashHandler.warpAndAccrue(1 days);
        assertGt(pair.ledger0().totalBorrowed, 0, "no token0 debt stands before the flash");
        assertGt(pair.ledger0().interestMultiplier, RAY, "the debt accrued nothing before the flash");
        uint8[3] memory doors = [_flashHandler.FLASH_DOOR_REPAY(), _flashHandler.FLASH_DOOR_BORROW(), 0];
        uint256[3] memory seeds = [uint256(0), (uint256(40) << 161) | (uint256(1000e18) << 2), 0];
        _flashHandler.flashWithNestedActions(true, 50_000e18, 1, true, doors, seeds);

        assertEq(_flashHandler.flashDoorRuns(_flashHandler.FLASH_DOOR_REPAY()), 1, "the repay inside did not run");
        assertEq(_flashHandler.flashDoorRuns(_flashHandler.FLASH_DOOR_BORROW()), 1, "the borrow inside did not run");
        assertEq(_flashHandler.flashesRepaid(), 1, "the flash was not repaid");
        assertGt(pair.ledger0().totalBorrowed, 0, "the borrow inside the flash opened no loan");
        assertEq(pair.ledger0().interestMultiplier, RAY, "the new loan did not open on a reset multiplier");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_flashLoan_refusesAFlashOfEitherTokenAndTheSurplusSkimInsideTheCallback() public {
        _flashHandler.flashRefusesANestedFlash(true, 50_000e18);
        _flashHandler.flashRefusesTheSurplusSkim(false, true, 50_000e18);

        assertEq(_flashHandler.flashNestedFlashRefusals(), 2, "a nested flash of each token was not refused");
        assertEq(_flashHandler.flashSurplusSkimRefusals(), 1, "the surplus skim was not refused");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_everyIdentityHoldsAcrossFlashesWithNestedActions() public view {
        _assertEveryStatefulIdentity();
    }

    function afterInvariant() external view virtual override {
        _logFlashReach();
    }

    function _arrangeSomethingForEveryDoor() internal {
        _flashHandler.supplyLend(true, 50_000e18);
        _flashHandler.supplyLend(false, 50_000e18);
        _flashHandler.openLoan(true, 500_000e18, 40);
        _flashHandler.openLoan(false, 200_000e18, 12);
        _flashHandler.placeLimitOrder(true, false, 3, 40_000e18);
        _flashHandler.placeLimitOrder(false, true, 3, 40_000e18);
        _flashHandler.placeLiquidityPosition(0, 5, 40_000e18);
    }

    function _flashOnce(bool flashToken0, uint8 door) internal {
        _flashHandler.flashWithNestedActions(
            flashToken0, 50_000e18, 0, true, [door, 0, 0], [uint256(keccak256(abi.encode(door))), 0, 0]
        );
    }

    function _newHandler() internal virtual override returns (UniPoolPairInvariantHandler handler_) {
        _flashHandler = new FlashNestedHandler(pair, token0, token1, this);
        handler_ = _flashHandler;
    }

    function _handlerSelectors() internal view virtual override returns (bytes4[] memory selectors_) {
        bytes4[] memory base = super._handlerSelectors();
        selectors_ = new bytes4[](base.length + 10);
        for (uint256 i; i < base.length; ++i) {
            selectors_[i] = base[i];
        }
        for (uint256 i; i < 8; ++i) {
            selectors_[base.length + i] = FlashNestedActions.flashWithNestedActions.selector;
        }
        selectors_[base.length + 8] = FlashNestedActions.flashRefusesANestedFlash.selector;
        selectors_[base.length + 9] = FlashNestedActions.flashRefusesTheSurplusSkim.selector;
    }

    function _logFlashReach() internal view {
        console.log("flashes repaid / unrepaid:", _flashHandler.flashesRepaid(), _flashHandler.flashesRefused());
        console.log("flashes repaid out of nested proceeds:", _flashHandler.flashesRepaidFromProceeds());
        for (uint8 door; door < _flashHandler.FLASH_DOORS(); ++door) {
            console.log(
                string.concat("door ", _doorName(door), " ran / refused / cash short:"),
                _flashHandler.flashDoorRuns(door),
                _flashHandler.flashDoorRefusals(door),
                _flashHandler.flashDoorCashShorts(door)
            );
        }
        console.log("ticks liquidated inside a flash:", _flashHandler.flashNestedLiquidatedTicks());
        console.log("unlends refused after a borrow in the same flash:", _flashHandler.flashLentExitRefusals());
        console.log(
            "nested flashes / surplus skims refused:",
            _flashHandler.flashNestedFlashRefusals(),
            _flashHandler.flashSurplusSkimRefusals()
        );
        console.log(
            "follow-up flashes / swaps / skims:",
            _flashHandler.flashFollowUpFlashes(),
            _flashHandler.flashFollowUpSwaps(),
            _flashHandler.flashFollowUpSkims()
        );
    }

    function _doorName(uint8 door) internal pure returns (string memory name_) {
        string[11] memory names = [
            "swap for token0",
            "swap for token1",
            "repay",
            "cancel",
            "collect",
            "unlend",
            "close liquidity",
            "borrow",
            "lend",
            "place order",
            "liquidate"
        ];
        name_ = names[door];
    }
}
