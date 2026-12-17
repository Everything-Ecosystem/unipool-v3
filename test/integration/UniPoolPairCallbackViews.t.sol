// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { BorrowParams, LoanId, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

struct CallbackReading {
    bytes ledger;
    bytes backing0;
    bytes backing1;
    uint256 exitBase0;
    uint256 exitBase1;
    uint256 flash0;
    uint256 flash1;
    uint256 balance0;
    uint256 balance1;
}

function ledgerCalls() pure returns (bytes[] memory calls_) {
    calls_ = new bytes[](19);
    calls_[0] = abi.encodeCall(IUniPoolPairViews.getReserves, ());
    calls_[1] = abi.encodeCall(IUniPoolPairViews.getCurveParams, ());
    calls_[2] = abi.encodeCall(IUniPoolPairViews.getOracleState, ());
    calls_[3] = abi.encodeCall(IUniPoolPairViews.getPriceBand, ());
    calls_[4] = abi.encodeCall(IUniPoolPairViews.getSideLedger, (true));
    calls_[5] = abi.encodeCall(IUniPoolPairViews.getSideLedger, (false));
    calls_[6] = abi.encodeCall(IUniPoolPairViews.getTotalBorrowed0, ());
    calls_[7] = abi.encodeCall(IUniPoolPairViews.getTotalBorrowed1, ());
    calls_[8] = abi.encodeCall(IUniPoolPairViews.getAccumulatedProtocolFees, ());
    calls_[9] = abi.encodeCall(IUniPoolPairViews.getNextLoanId, ());
    calls_[10] = abi.encodeCall(IUniPoolPairViews.getLPSupply, ());
    calls_[11] = abi.encodeCall(IUniPoolPairViews.getInterestMultiplier0, ());
    calls_[12] = abi.encodeCall(IUniPoolPairViews.getInterestMultiplier1, ());
    calls_[13] = abi.encodeCall(IUniPoolPairViews.getLastUpdateTimestamp, ());
    calls_[14] = abi.encodeCall(IUniPoolPairViews.getFreeReserve, (true));
    calls_[15] = abi.encodeCall(IUniPoolPairViews.getFreeReserve, (false));
    calls_[16] = abi.encodeWithSignature("quoteAmountOut(bool,uint128)", true, uint128(1000e18));
    calls_[17] = abi.encodeWithSignature("quoteAmountOut(bool,uint128)", false, uint128(1000e18));
    calls_[18] = abi.encodeCall(IUniPoolPairViews.getMintBasis, ());
}

function backingCalls(address supplier, bool isToken0) pure returns (bytes[] memory calls_) {
    calls_ = new bytes[](3);
    calls_[0] = abi.encodeCall(IUniPoolPairViews.getEscrowPayoutBase, (isToken0));
    calls_[1] = abi.encodeCall(IUniPoolPairViews.getRoundingSurplus, (isToken0));
    calls_[2] = abi.encodeCall(IUniPoolPairViews.getMaxUnlendShares, (supplier, isToken0));
}

function answersOf(address pair, bytes[] memory calls) view returns (bytes memory answers_) {
    for (uint256 i; i < calls.length; ++i) {
        (bool ok, bytes memory ret) = pair.staticcall(calls[i]);
        require(ok, "a view reverted");
        answers_ = bytes.concat(answers_, abi.encode(ret));
    }
}

function readThroughCallback(IUniPoolPair pair, IERC20 token0, IERC20 token1, address supplier)
    view
    returns (CallbackReading memory reading_)
{
    reading_.ledger = answersOf(address(pair), ledgerCalls());
    reading_.backing0 = answersOf(address(pair), backingCalls(supplier, true));
    reading_.backing1 = answersOf(address(pair), backingCalls(supplier, false));
    (, reading_.exitBase0) = pair.getEscrowPayoutBase(true);
    (, reading_.exitBase1) = pair.getEscrowPayoutBase(false);
    reading_.flash0 = pair.maxFlashLoan(address(token0));
    reading_.flash1 = pair.maxFlashLoan(address(token1));
    reading_.balance0 = token0.balanceOf(address(pair));
    reading_.balance1 = token1.balanceOf(address(pair));
}

contract CallbackViewReader is
    IUniPoolSwapCallback,
    IUniPoolPairBorrowCallback,
    IUniPoolPairRepayCallback,
    IUniPoolFlashBorrower
{
    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;
    address internal immutable SUPPLIER;

    CallbackReading internal _beforePayment;
    CallbackReading internal _afterPayment;
    uint256 public callbacks;

    constructor(IUniPoolPair pair, IERC20 token0, IERC20 token1, address supplier) {
        PAIR = pair;
        TOKEN0 = token0;
        TOKEN1 = token1;
        SUPPLIER = supplier;
    }

    function swap(SwapParams calldata params) external {
        PAIR.swap(params);
    }

    function borrow(BorrowParams calldata params) external returns (LoanId loanId_, bytes memory batch_) {
        (loanId_,, batch_) = PAIR.borrow(params);
    }

    function repay(RepayParams calldata params, bytes calldata batch) external returns (bool repaid_) {
        (repaid_,,) = PAIR.repay(params, batch);
    }

    function flash(address token, uint256 amount) external {
        PAIR.flashLoan(token, amount, "");
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        _beforePayment = _read();
        token.transfer(msg.sender, amount);
        _afterPayment = _read();
        ++callbacks;
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata
    ) external {
        _beforePayment = _read();
        token.transfer(to, amount);
        if (loanFee != 0) token.transfer(feeTo, loanFee);
        _afterPayment = _read();
        ++callbacks;
    }

    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address to, bytes calldata) external {
        _beforePayment = _read();
        token.transfer(to, amount);
        _afterPayment = _read();
        ++callbacks;
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        _beforePayment = _read();
        IERC20(token).approve(msg.sender, amount + fee);
        _afterPayment = _read();
        ++callbacks;
    }

    function readings()
        external
        view
        returns (CallbackReading memory beforePayment_, CallbackReading memory afterPayment_)
    {
        (beforePayment_, afterPayment_) = (_beforePayment, _afterPayment);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == type(IERC165).interfaceId || interfaceId == type(IUniPoolSwapCallback).interfaceId
            || interfaceId == type(IUniPoolPairBorrowCallback).interfaceId
            || interfaceId == type(IUniPoolPairRepayCallback).interfaceId;
    }

    function _read() internal view returns (CallbackReading memory reading_) {
        reading_ = readThroughCallback(PAIR, TOKEN0, TOKEN1, SUPPLIER);
    }
}

contract UniPoolPairCallbackViewsTest is UniPoolPairFillFixture {
    uint128 internal constant SWAP = 20_000e18;
    uint128 internal constant LOAN = 50_000e18;
    uint128 internal constant SUPPLY = 10_000e18;
    uint256 internal constant FLASH = 300_000e18;

    address internal supplier = address(0x5099);

    IUniPoolPair internal views;
    CallbackViewReader internal actor;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        actor = new CallbackViewReader(views, IERC20(address(token0)), IERC20(address(token1)), supplier);
        token0.mint(address(actor), 5_000_000e18);
        token1.mint(address(actor), 1_000_000e18);

        token0.mint(supplier, SUPPLY);
        token1.mint(supplier, SUPPLY);
        vm.startPrank(supplier);
        token0.approve(address(pair), SUPPLY);
        token1.approve(address(pair), SUPPLY);
        pair.lendAssets(true, SUPPLY, supplier);
        pair.lendAssets(false, SUPPLY, supplier);
        vm.stopPrank();
    }

    function _read() internal view returns (CallbackReading memory reading_) {
        reading_ = readThroughCallback(views, IERC20(address(token0)), IERC20(address(token1)), supplier);
    }

    function _readings() internal view returns (CallbackReading memory before_, CallbackReading memory afterwards_) {
        assertEq(actor.callbacks(), 1, "the callback ran once");
        (before_, afterwards_) = actor.readings();
    }

    function _differ(bytes memory a, bytes memory b) internal pure returns (bool differ_) {
        differ_ = keccak256(a) != keccak256(b);
    }

    function _borrowThroughTheActor() internal returns (LoanId loanId_, bytes memory batch_) {
        BorrowParams memory params = _token1BorrowParams(address(actor), LOAN, 4);
        (loanId_, batch_) = actor.borrow(params);
    }

    function test_swapCallback_ledgerAndPricingViewsReadThePostSwapPairAndBalancesLackTheInput() public {
        CallbackReading memory pre = _read();
        actor.swap(SwapParams({ amountIn: SWAP, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        CallbackReading memory post = _read();
        (CallbackReading memory before, CallbackReading memory afterwards) = _readings();

        assertTrue(_differ(pre.ledger, post.ledger), "the swap moves the ledgers");
        assertEq(before.ledger, post.ledger, "before the payment every ledger and pricing view is the post-swap pair");
        assertEq(before.balance0, post.balance0, "the output has left");
        assertEq(before.backing0, post.backing0, "the output side's payout base, surplus and exit room are final");
        assertEq(before.flash0, post.flash0, "the output side's flashable balance is final");
        assertEq(before.balance1, pre.balance1, "the input has not arrived");
        assertEq(before.flash1, pre.flash1, "the input side's flashable balance lacks the input");
        assertLe(before.exitBase1, post.exitBase1, "the input side's payout base is not overstated meanwhile");

        assertEq(afterwards.ledger, post.ledger, "the payment writes no ledger");
        assertEq(afterwards.backing0, post.backing0, "the output side after the payment");
        assertEq(afterwards.backing1, post.backing1, "the input side's payout base, surplus and exit room are final");
        assertEq(afterwards.balance1, post.balance1, "the input arrived");
        assertEq(afterwards.flash1, post.flash1, "the input is flashable");
        assertEq(post.balance1, pre.balance1 + SWAP, "the whole input and nothing else");
    }

    function test_borrowCallback_viewsShowTheLoanBookedWhileBalancesShowNeitherLeg() public {
        CallbackReading memory pre = _read();
        _borrowThroughTheActor();
        CallbackReading memory post = _read();
        (CallbackReading memory before, CallbackReading memory afterwards) = _readings();

        assertTrue(_differ(pre.ledger, post.ledger), "the borrow moves the ledgers");
        assertEq(before.ledger, post.ledger, "the debt, the collateral escrow, the fee and the loan id are booked");
        assertEq(before.balance0, pre.balance0, "the collateral has not arrived");
        assertEq(before.balance1, pre.balance1, "the borrowed tokens have not left");
        assertEq(before.flash0, pre.flash0, "the collateral side's flashable balance");
        assertEq(before.flash1, pre.flash1, "the borrowed side's flashable balance");
        assertGe(before.exitBase1, post.exitBase1, "the borrowed side's payout base still counts the tokens to leave");

        assertEq(afterwards.ledger, post.ledger, "the payment writes no ledger");
        assertEq(afterwards.balance0, post.balance0, "the collateral and the fee arrived");
        assertEq(afterwards.backing0, post.backing0, "the collateral side's payout base, surplus and exit room");
        assertEq(afterwards.balance1, pre.balance1, "the borrowed tokens leave after the callback");
        assertEq(post.balance1, pre.balance1 - LOAN, "the whole loan leaves and nothing else");
        assertGt(post.balance0, pre.balance0, "the collateral stays in the pair");
    }

    function test_repayCallback_viewsShowTheLoanRepaidWhileBalancesShowNeitherLeg() public {
        (LoanId loanId, bytes memory batch) = _borrowThroughTheActor();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        CallbackReading memory pre = _read();

        bool repaid = actor.repay(
            RepayParams({
                loanId: loanId,
                amount: LOAN,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            }),
            batch
        );
        CallbackReading memory post = _read();
        assertTrue(repaid, "the loan is repaid");
        assertEq(actor.callbacks(), 2, "the borrow and the repay each called back once");
        (CallbackReading memory before, CallbackReading memory afterwards) = actor.readings();

        assertTrue(_differ(pre.ledger, post.ledger), "the repay moves the ledgers");
        assertEq(before.ledger, post.ledger, "the loan reads repaid and its collateral released");
        assertEq(before.balance1, pre.balance1, "the repayment has not arrived");
        assertEq(before.balance0, pre.balance0, "the collateral has not left");
        assertEq(before.flash1, pre.flash1, "the borrowed side's flashable balance");
        assertEq(before.flash0, pre.flash0, "the collateral side's flashable balance");

        assertEq(afterwards.ledger, post.ledger, "the payment writes no ledger");
        assertEq(afterwards.balance1, post.balance1, "the repayment arrived");
        assertEq(afterwards.backing1, post.backing1, "the borrowed side's payout base, surplus and exit room");
        assertEq(afterwards.balance0, pre.balance0, "the collateral leaves after the callback");
        assertLt(post.balance0, pre.balance0, "the collateral left the pair");
        assertGe(post.balance1, pre.balance1 + LOAN, "the principal and its interest arrived");
    }

    function test_flashCallback_everyViewButTheFlashableBalanceReadsThePairBeforeTheFlash() public {
        CallbackReading memory pre = _read();
        actor.flash(address(token1), FLASH);
        CallbackReading memory post = _read();
        (CallbackReading memory before, CallbackReading memory afterwards) = _readings();

        assertEq(before.ledger, pre.ledger, "a flash writes no ledger");
        assertEq(before.backing0, pre.backing0, "the other side's payout base, surplus and exit room");
        assertEq(before.backing1, pre.backing1, "the flashed side values the principal as present");
        assertEq(before.exitBase1, pre.exitBase1, "the flashed side's payout base");
        assertEq(before.flash0, pre.flash0, "the other token stays flashable in full");
        assertEq(before.flash1, pre.flash1 - FLASH, "the flashed token is flashable less the principal");
        assertEq(before.balance1, pre.balance1 - FLASH, "the principal is out");

        assertEq(afterwards.ledger, pre.ledger, "the approval writes no ledger");
        assertEq(afterwards.backing1, pre.backing1, "the approval moves no payout base");
        assertEq(post.ledger, pre.ledger, "the pair's ledgers after the flash");
        assertEq(post.backing0, pre.backing0, "the other side after the flash");
        assertEq(post.backing1, pre.backing1, "the flashed side after the flash");
        assertEq(post.flash1, pre.flash1, "the principal is back");
        assertEq(post.balance0, pre.balance0, "the other token never moved");
    }
}
