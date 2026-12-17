// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import {
    Action,
    BorrowParams,
    Delegation,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    OrderExit,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { MockAggregator, MockPermit2 } from "./UniPoolRouter/utils/Mocks.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRehomeStaysWithTheOwnerTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant SIZE = 100e18;
    uint128 internal constant OWN_SUPPLY = 40e18;

    address internal carol = address(0xCA201);
    address internal bob = address(0xB0B2);
    address internal mallory = address(0xBAD);

    LoanId[] internal t1Loans;

    struct Position {
        uint128 raw;
        uint128 shares;
    }

    function test_cancelOrder_lentReHomeNamingAThirdPartyCreditsTheMakerAndLeavesTheThirdPartyAsItWas() public {
        _openRegime();
        _lendFor(carol, true, OWN_SUPPLY);
        uint256 lentId = _place(maker, true, SIZE, _spotTick() - 4, true);
        _ladderT0To(_v().getSideCap(true));
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        Order memory order = _v().getOrder(lentId);
        Position memory carolBefore = _position(carol, true);
        uint256 carolCash = token0.balanceOf(carol);

        vm.startPrank(maker);
        uint256 cancelled = pair.cancelOrder(lentId, 0, false, carol);
        vm.stopPrank();

        assertEq(cancelled, 0, "setup: the side re-homes the order instead of paying it");
        Position memory carolAfter = _position(carol, true);
        assertEq(carolAfter.raw, carolBefore.raw, "the named third party's principal is unchanged");
        assertEq(carolAfter.shares, carolBefore.shares, "and so are its shares");
        assertEq(token0.balanceOf(carol), carolCash, "the re-home pays the third party no cash");
        Position memory makerAfter = _position(maker, true);
        assertEq(makerAfter.shares, order.inputShares, "the order's whole share stack is the maker's");
        assertEq(makerAfter.raw, SIZE, "with its principal");
        assertGt(_value(makerAfter.shares, true), SIZE, "setup: the re-homed stack carries growth");
    }

    function test_cancelOrder_lentReHomeStillPaysTheFilledOutputToTheRecipient() public {
        _openRegime();
        int24 tick = _spotTick();
        uint256 lentId = _place(maker, true, SIZE, tick, true);
        _fillAtTick(tick, 20e18);
        _ladderT0To(_v().getSideCap(true));
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        uint256 carolOutput = token1.balanceOf(carol);
        uint256 makerOutput = token1.balanceOf(maker);

        vm.startPrank(maker);
        uint256 cancelled = pair.cancelOrder(lentId, 0, false, carol);
        vm.stopPrank();

        assertEq(cancelled, 0, "setup: the resting leg re-homes");
        assertGt(token1.balanceOf(carol) - carolOutput, 0, "the filled output is paid to the recipient in cash");
        assertEq(token1.balanceOf(maker), makerOutput, "and none of it to the maker");
        assertEq(_position(carol, true).shares, 0, "the recipient takes no shares");
        assertGt(_position(maker, true).shares, 0, "the resting leg re-homes onto the maker");
    }

    function test_exitOrders_lentCancelReHomeCreditsTheMakerWhileTheBatchRecipientTakesTheCash() public {
        _openRegime();
        int24 tick = _spotTick();
        uint256 plainId = _place(maker, true, SIZE, tick - 2, false);
        uint256 lentId = _place(maker, true, SIZE, tick - 4, true);
        _ladderT0To(_v().getSideCap(true));
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        Order memory order = _v().getOrder(lentId);
        uint256 carolCash = token0.balanceOf(carol);
        uint256 makerCash = token0.balanceOf(maker);
        OrderExit[] memory exits = new OrderExit[](2);
        exits[0] = _cancelExit(plainId);
        exits[1] = _cancelExit(lentId);

        vm.startPrank(maker);
        pair.exitOrders(exits, carol);
        vm.stopPrank();

        assertEq(token0.balanceOf(carol) - carolCash, SIZE, "the plain cancel's cash goes to the batch recipient");
        assertEq(token0.balanceOf(maker), makerCash, "the maker takes no cash");
        Position memory carolAfter = _position(carol, true);
        assertEq(carolAfter.shares, 0, "the batch recipient takes no shares");
        assertEq(carolAfter.raw, 0, "nor any principal");
        Position memory makerAfter = _position(maker, true);
        assertEq(makerAfter.shares, order.inputShares, "the lent cancel re-homes onto the maker");
        assertEq(makerAfter.raw, SIZE, "with its principal");
    }

    function test_repay_lentCollateralReHomeNamingAThirdPartyCreditsTheOwnerAndLeavesTheThirdPartyAsItWas() public {
        _openRegime();
        _lendFor(carol, false, OWN_SUPPLY);
        LoanInfo memory loan = _lentLoanAtCollateralCap(borrower);
        Position memory carolBefore = _position(carol, false);
        uint256 carolCash = token1.balanceOf(carol);

        _repayFull(borrower, loan, carol);

        assertEq(token1.balanceOf(carol), carolCash, "setup: the side re-homes the release, paying no cash");
        Position memory carolAfter = _position(carol, false);
        assertEq(carolAfter.raw, carolBefore.raw, "the named third party's principal is unchanged");
        assertEq(carolAfter.shares, carolBefore.shares, "and so are its shares");
        Position memory ownerAfter = _position(borrower, false);
        assertEq(ownerAfter.shares, loan.collateralShares, "the collateral's whole share stack is the owner's");
        assertEq(ownerAfter.raw, loan.collateral - loan.collateralWedge, "with its lent principal");
        assertGt(_value(ownerAfter.shares, false), ownerAfter.raw, "setup: the re-homed stack carries growth");
    }

    function test_repay_lentCollateralCashRouteStillPaysTheNamedRecipient() public {
        _openRegime();
        _tryBorrowToken0(50e18, 8, true);
        LoanInfo memory loan = _v().getLoan(loans[0]);
        assertGt(loan.collateralShares, 0, "setup: the loan owns collateral shares");
        uint256 carolCash = token1.balanceOf(carol);
        uint256 ownerCash = token1.balanceOf(borrower);

        _repayFull(borrower, loan, carol);

        assertGt(token1.balanceOf(carol) - carolCash, 0, "the cash route pays the named recipient");
        assertEq(token1.balanceOf(borrower), ownerCash, "and not the owner");
        assertEq(_position(carol, false).shares, 0, "no position is credited to the recipient");
        assertEq(_position(borrower, false).shares, 0, "nor to the owner");
    }

    function test_routerExecuteFor_lentRepayReHomeNamingTheRouterCreditsTheSigner() public {
        UniPoolRouter router = _deployRouter();
        (address alice, uint256 aliceKey) = makeAddrAndKey("alice");
        _openRegime();
        LoanInfo memory loan = _lentLoanAtCollateralCap(alice);
        token0.mint(alice, 1000e18);
        vm.prank(alice);
        token0.approve(address(router), type(uint256).max);
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loans[0],
                    amount: loan.amount,
                    to: address(router),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.TransferFrom, alice)
                })
            )
        });

        _runThroughRouter(router, alice, aliceKey, actions);
        (, address supplyToken1) = _v().getSupplyTokens();
        _sweepAs(router, mallory, supplyToken1);

        assertEq(_position(alice, false).shares, loan.collateralShares, "the re-homed shares are the signer's");
        Position memory routerAfter = _position(address(router), false);
        assertEq(routerAfter.shares, 0, "no shares land on the router");
        assertEq(routerAfter.raw, 0, "nor any principal");
        assertEq(_position(mallory, false).shares, 0, "the next caller's sweep takes nothing");
    }

    function test_routerExecuteFor_lentCancelReHomeNamingTheRouterCreditsTheSigner() public {
        UniPoolRouter router = _deployRouter();
        (address alice, uint256 aliceKey) = makeAddrAndKey("alice");
        _openRegime();
        uint256 orderId = _place(alice, true, SIZE, _spotTick() - 4, true);
        _ladderT0To(_v().getSideCap(true));
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        Order memory order = _v().getOrder(orderId);
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            data: abi.encode(orderId, uint256(0), false, address(router))
        });

        _runThroughRouter(router, alice, aliceKey, actions);
        (address supplyToken0,) = _v().getSupplyTokens();
        _sweepAs(router, mallory, supplyToken0);

        assertEq(_v().getOrder(orderId).owner, address(0), "the order left the book");
        assertEq(_position(alice, true).shares, order.inputShares, "the re-homed shares are the signer's");
        assertEq(_position(address(router), true).shares, 0, "no shares land on the router");
        assertEq(_position(mallory, true).shares, 0, "the next caller's sweep takes nothing");
    }

    function extBorrowT1(uint128 amount, int16 margin) external returns (LoanId id_) {
        require(msg.sender == address(this), "self");
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        int24 liqTick = _v()
            .calcTickAtPrice((r0 * WAD) / r1, _v().getInterestMultiplier1(), _v().previewYieldAccumulator(false), true)
        + _v().getTickBuffer() + margin;
        BorrowParams memory bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: bob,
            to: bob,
            callbackData: ""
        });
        token0.mint(bob, 100_000_000e18);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _v() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _position(address who, bool isToken0) internal view returns (Position memory p_) {
        (p_.raw, p_.shares,) = _v().getSupplyPosition(who, isToken0);
    }

    function _value(uint128 shares, bool isToken0) internal view returns (uint256 value_) {
        value_ = uint256(shares).fullMulDiv(isToken0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex, RAY);
    }

    function _lendFor(address who, bool isToken0, uint128 amount) internal {
        if (isToken0) token0.mint(who, amount);
        else token1.mint(who, amount);
        vm.startPrank(who);
        if (isToken0) token0.approve(address(pair), amount);
        else token1.approve(address(pair), amount);
        pair.lendAssets(isToken0, amount, who);
        vm.stopPrank();
    }

    function _cancelExit(uint256 orderId) internal pure returns (OrderExit memory exit_) {
        exit_ = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            orderId: orderId,
            amount: 0,
            requireCash: false,
            tick: 0
        });
    }

    function _fillAtTick(int24 tick, uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _lentLoanAtCollateralCap(address owner) internal returns (LoanInfo memory loan_) {
        _tryBorrowToken0(50e18, 8, true);
        if (owner != borrower) {
            vm.startPrank(borrower);
            pair.transferLoan(loans[0], owner);
            vm.stopPrank();
        }
        loan_ = _v().getLoan(loans[0]);
        assertGt(loan_.collateralShares, 0, "setup: the loan owns collateral shares");
        _ladderT1Toward((_v().getSideCap(false) * 70) / 100);
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        _ladderT1To(_v().getSideCap(false));
        loan_ = _v().getLoan(loans[0]);
    }

    function _repayFull(address owner, LoanInfo memory loan, address to) internal {
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, _v().getInterestMultiplier0());
        token0.mint(owner, owed + 10e18);
        vm.startPrank(owner);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: to,
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _deployRouter() internal returns (UniPoolRouter router_) {
        router_ = deployRouter(
            address(this),
            address(factory),
            address(new MockPermit2()),
            address(new WETH9()),
            address(new MockAggregator()),
            address(0),
            address(0)
        );
    }

    function _runThroughRouter(UniPoolRouter router, address signer, uint256 key, Action[] memory actions) internal {
        Delegation memory d = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _v().hashDelegation(signer, d));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), d, abi.encodePacked(r, s, v), LoanBook.batchesFor(address(pair), d));
        vm.prank(signer);
        LoanBook.routerExecute(router, abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR))), inputs);
    }

    function _sweepAs(UniPoolRouter router, address who, address token) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(token, who, uint256(0), uint256(0));
        vm.prank(who);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.SWEEP))), inputs);
    }

    function _openRegime() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _v();
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);
    }

    function _ladderT0To(uint256 target) internal {
        for (uint256 j = 0; j < 250; j++) {
            uint256 remaining = target - pair.ledger0().totalBorrowed;
            if (remaining == 0) break;
            _tryBorrowToken0(uint128(remaining < 20e18 ? remaining : 20e18), int16(int256(6 + j)));
        }
        assertEq(pair.ledger0().totalBorrowed, target, "setup: the token0 debt reached the cap");
    }

    function _ladderT1To(uint256 target) internal {
        for (uint256 j = 0; j < 120; j++) {
            uint256 remaining = target - pair.ledger1().totalBorrowed;
            if (remaining == 0) break;
            try this.extBorrowT1(uint128(remaining < 25e18 ? remaining : 25e18), int16(int256(6 + j / 2))) returns (
                LoanId id
            ) {
                t1Loans.push(id);
            } catch { }
        }
        assertEq(pair.ledger1().totalBorrowed, target, "setup: the token1 debt reached the cap");
    }

    function _ladderT1Toward(uint256 target) internal {
        for (uint256 j = 0; j < 200; j++) {
            uint256 have = pair.ledger1().totalBorrowed;
            if (have >= target) break;
            uint256 remaining = target - have;
            try this.extBorrowT1(uint128(remaining < 25e18 ? remaining : 25e18), int16(int256(6 + j / 2))) { } catch { }
        }
    }
}
