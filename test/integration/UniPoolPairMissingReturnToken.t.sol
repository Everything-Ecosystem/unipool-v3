// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";

import {
    BorrowMultipleParams,
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanParams,
    OrderExit,
    OrderPlacement,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { ITokenModel, UniPoolPairTokenModelFixture } from "./UniPoolPairTokenModelFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract MissingReturnToken {
    string public name = "Missing Return";
    string public symbol = "MRT";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
    }

    function transfer(address to, uint256 amount) external {
        _transfer(msg.sender, to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) external {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
    }

    function _transfer(address from, address to, uint256 amount) internal {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

contract ForceApprovingFlashBorrower is IUniPoolFlashBorrower {
    using SafeERC20 for IERC20;

    function flash(IUniPoolPair target, address token, uint256 amount) external {
        target.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        IERC20(token).forceApprove(msg.sender, amount + fee);
    }
}

abstract contract UniPoolPairMissingReturnTokenDoors is UniPoolPairTokenModelFixture {
    uint128 internal constant SUPPLY = 10_000e18;
    uint256 internal constant FLASH = 25_000e18;
    uint256 internal constant DONATION = 1e18;
    uint256 internal constant LOANS = 2;

    address internal _payee = address(0xFA1EE);

    function test_createPairWithConfig_pullsAndApprovesAGenesisPaidInATokenThatReturnsNothing() public view {
        assertEq(_token0.balanceOf(address(_pair)), GENESIS0, "the pair holds the token0 genesis");
        assertEq(_token1.balanceOf(address(_pair)), GENESIS1, "and the token1 genesis");
        assertEq(_token0.balanceOf(address(_factory)), 0, "the factory kept no token0");
        assertEq(_token1.balanceOf(address(_factory)), 0, "nor token1");
        assertGt(_lpBalance(_lp), 0, "the creator's recipient holds the genesis liquidity");
    }

    function test_mint_thenBurnMoveATokenThatReturnsNothing() public {
        (uint256 reserve0, uint256 reserve1) = _v().getReserves();
        (uint128 amount0, uint128 amount1) = (uint128(reserve0 / 10), uint128(reserve1 / 10));
        uint256 pair0 = _token0.balanceOf(address(_pair));
        uint256 pair1 = _token1.balanceOf(address(_pair));

        vm.prank(_lender);
        uint256 liquidity = _pair.mint(amount0, amount1, _lender, "");
        assertEq(_lpBalance(_lender), liquidity, "the provider holds the minted liquidity");
        assertEq(_token0.balanceOf(address(_pair)) - pair0, amount0, "the mint pulled its token0");
        assertEq(_token1.balanceOf(address(_pair)) - pair1, amount1, "and its token1");

        uint256 held0 = _token0.balanceOf(_lender);
        uint256 held1 = _token1.balanceOf(_lender);
        vm.prank(_lender);
        (uint128 burned0, uint128 burned1) = _pair.burn(liquidity, address(0));
        assertGt(uint256(burned0) * burned1, 0, "the burn pays both legs");
        assertEq(_token0.balanceOf(_lender) - held0, burned0, "its token0");
        assertEq(_token1.balanceOf(_lender) - held1, burned1, "and its token1");
        _check("after a mint and a burn");
    }

    function test_swap_bothWaysMovesATokenThatReturnsNothing() public {
        _assertSwapTrades(true);
        _assertSwapTrades(false);
    }

    function test_fillTick_ofEitherSidesOrderMovesATokenThatReturnsNothing() public {
        _assertFillTrades(true);
        _assertFillTrades(false);
    }

    function test_placeOrder_thenCancelMovesATokenThatReturnsNothing() public {
        _assertOrderRestsAndCancels(true);
        _assertOrderRestsAndCancels(false);
    }

    function test_collectOrder_ofEitherSidesFilledOrderPaysATokenThatReturnsNothing() public {
        _assertFilledOrderCollects(true);
        _assertFilledOrderCollects(false);
    }

    function test_placeOrders_refundAndTheBatchCloseMoveATokenThatReturnsNothing() public {
        _assertBatchRefundsAndCloses(true);
        _assertBatchRefundsAndCloses(false);
    }

    function test_placeLiquidity_thenCloseMovesATokenThatReturnsNothing() public {
        _assertLiquidityPositionOpensAndCloses(true);
        _assertLiquidityPositionOpensAndCloses(false);
    }

    function test_borrow_thenRepayMovesATokenThatReturnsNothing() public {
        _assertLoanOpensAndRepays(true);
        _assertLoanOpensAndRepays(false);
    }

    function test_borrowMultiple_pullsAndPaysATokenThatReturnsNothing() public {
        _assertBatchLoanOpens(true);
        _assertBatchLoanOpens(false);
    }

    function test_lendAssets_thenUnlendSharesMovesATokenThatReturnsNothing() public {
        _assertSupplyEntersAndExits(true);
        _assertSupplyEntersAndExits(false);
    }

    function test_flashLoan_lendsAndPullsBackATokenThatReturnsNothing() public {
        _assertFlashRoundTrips(true);
        _assertFlashRoundTrips(false);
    }

    function test_distributeProtocolFees_paysTheCollectorInATokenThatReturnsNothing() public {
        _assertFeePotIsPaid(true);
        _assertFeePotIsPaid(false);
    }

    function test_skimSurplus_paysATokenThatReturnsNothing() public {
        _assertSurplusIsSkimmed(true);
        _assertSurplusIsSkimmed(false);
    }

    function _modelIsToken0() internal pure virtual returns (bool isToken0_);

    function _deployTokens() internal override returns (ITokenModel token0_, ITokenModel token1_) {
        ITokenModel model = ITokenModel(address(new MissingReturnToken()));
        ITokenModel standard = ITokenModel(address(new MockERC20("Standard", "STD")));
        (token0_, token1_) = _modelIsToken0() ? (model, standard) : (standard, model);
    }

    function _assertSwapTrades(bool isToken0Out) internal {
        uint128 amountIn = isToken0Out ? 1000e18 : 2000e18;
        uint256 paid = _token(!isToken0Out).balanceOf(_taker);
        uint256 received = _token(isToken0Out).balanceOf(_taker);

        _swap(_taker, isToken0Out, amountIn);

        assertEq(paid - _token(!isToken0Out).balanceOf(_taker), amountIn, "the swap pulled its input");
        assertGt(_token(isToken0Out).balanceOf(_taker), received, "and paid its output");
        _check("after a swap");
    }

    function _assertFillTrades(bool inputIsToken0) internal {
        int24 tick = _restingTick(inputIsToken0);
        vm.prank(_maker);
        _pair.placeOrderTracked(inputIsToken0, tick, ORDER, false, address(0));
        FillTickParams memory params =
            FillTickParams({ isToken0Out: inputIsToken0, tick: tick, amountIn: FUNDING / 2, amountOut: 0, to: _taker });
        uint256 paid = _token(!inputIsToken0).balanceOf(_taker);
        uint256 received = _token(inputIsToken0).balanceOf(_taker);

        vm.prank(_taker);
        (uint128 amountOut, uint128 amountInUsed) = _pair.fillTick(params);

        assertEq(amountOut, ORDER, "the fill takes the whole order");
        assertEq(_token(inputIsToken0).balanceOf(_taker) - received, amountOut, "the filler received it");
        assertEq(paid - _token(!inputIsToken0).balanceOf(_taker), amountInUsed, "and paid what the fill used");
        _check("after a fill");
    }

    function _assertOrderRestsAndCancels(bool inputIsToken0) internal {
        uint256 held = _token(inputIsToken0).balanceOf(_maker);
        uint256 orderId = _placeOrder(_maker, inputIsToken0, false);
        assertEq(held - _token(inputIsToken0).balanceOf(_maker), ORDER, "the order pulled its input");

        vm.prank(_maker);
        assertEq(_pair.cancelOrder(orderId, 0, false, address(0)), ORDER, "the cancel pays the whole order");
        assertEq(_token(inputIsToken0).balanceOf(_maker), held, "the maker has its input back");
        _check("after an order and its cancel");
    }

    function _assertFilledOrderCollects(bool inputIsToken0) internal {
        uint256 orderId = _placeOrder(_maker, inputIsToken0, false);
        _fillOrdersOf(inputIsToken0);
        uint256 held = _token(!inputIsToken0).balanceOf(_maker);

        vm.prank(_maker);
        (uint256 collected,) = _pair.collectOrder(orderId, address(0));

        assertGt(collected, 0, "the order was filled");
        assertEq(_token(!inputIsToken0).balanceOf(_maker) - held, collected, "and the maker collected the fill");
        _check("after a collect");
    }

    function _assertBatchRefundsAndCloses(bool isToken0) internal {
        int24 tick = _restingTick(isToken0);
        (uint128 amount0, uint128 amount1) = isToken0 ? (ORDER, uint128(0)) : (uint128(0), ORDER);
        vm.prank(_maker);
        _pair.placeLiquidity(tick, amount0, amount1, 0, address(0));
        OrderPlacement[] memory entries = new OrderPlacement[](1);
        entries[0] = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: ORDER,
            amount1Max: ORDER,
            minShares: 0
        });
        uint256 heldJoined = _token(isToken0).balanceOf(_maker);
        uint256 heldOther = _token(!isToken0).balanceOf(_maker);

        vm.prank(_maker);
        _pair.placeOrders(entries, address(0));
        assertEq(heldJoined - _token(isToken0).balanceOf(_maker), ORDER, "the join took the cell's own token");
        assertEq(_token(!isToken0).balanceOf(_maker), heldOther, "and the other token's maximum was refunded whole");

        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY),
            orderId: 0,
            amount: WAD,
            requireCash: false,
            tick: tick
        });
        vm.prank(_maker);
        _pair.exitOrders(exits, _payee);
        assertEq(_token(isToken0).balanceOf(_payee), 2 * uint256(ORDER), "the batch close paid both deposits");
        _check("after a batch refund and a batch close");
    }

    function _assertLiquidityPositionOpensAndCloses(bool isToken0) internal {
        int24 tick = _restingTick(isToken0);
        (uint128 amount0, uint128 amount1) = isToken0 ? (ORDER, uint128(0)) : (uint128(0), ORDER);
        uint256 held = _token(isToken0).balanceOf(_maker);

        vm.prank(_maker);
        (uint128 shares, uint128 pulled0, uint128 pulled1) = _pair.placeLiquidity(tick, amount0, amount1, 0, address(0));
        assertGt(shares, 0, "the deposit mints shares");
        assertEq(pulled0 + pulled1, ORDER, "for the whole offer");
        assertEq(held - _token(isToken0).balanceOf(_maker), ORDER, "pulled from the maker");

        vm.prank(_maker);
        (uint256 closed0, uint256 closed1) = _pair.closeLiquidity(tick, WAD, address(0));
        assertEq(closed0 + closed1, ORDER, "the close pays the deposit back");
        assertEq(_token(isToken0).balanceOf(_maker), held, "to the maker");
        _check("after a liquidity position and its close");
    }

    function _assertLoanOpensAndRepays(bool debtIsToken0) internal {
        BorrowParams memory params = _borrowParams(_borrower, debtIsToken0, _borrower);
        uint256 debtHeld = _token(debtIsToken0).balanceOf(_borrower);
        uint256 collateralHeld = _token(!debtIsToken0).balanceOf(_borrower);
        uint256 pot = _feePot(!debtIsToken0);

        vm.prank(_borrower);
        (LoanId loanId, uint128 collateral) = _pair.borrowTracked(params);
        uint256 loanFee = _feePot(!debtIsToken0) - pot;
        assertEq(_token(debtIsToken0).balanceOf(_borrower) - debtHeld, LOAN, "the borrow pays the loan");
        assertEq(
            collateralHeld - _token(!debtIsToken0).balanceOf(_borrower),
            uint256(collateral) + loanFee,
            "and pulls the collateral and the loan fee"
        );

        RepayParams memory repayParams = _repayInFull(loanId, address(0));
        vm.prank(_borrower);
        (bool repaid, uint256 remaining) = _pair.repay(repayParams);
        assertTrue(repaid, "the repay settles");
        assertEq(remaining, 0, "the loan is closed");
        assertEq(_token(debtIsToken0).balanceOf(_borrower), debtHeld, "the repay pulled the debt");
        assertEq(collateralHeld - _token(!debtIsToken0).balanceOf(_borrower), loanFee, "and handed the collateral back");
        _check("after a loan and its repay");
    }

    function _assertBatchLoanOpens(bool debtIsToken0) internal {
        _pair.updateState();
        int24 liquidationTick = _liquidationTick(debtIsToken0);
        LoanParams[] memory loans = new LoanParams[](LOANS);
        for (uint256 i; i < LOANS; ++i) {
            loans[i] = LoanParams({
                amountOut: LOAN, liquidationTick: liquidationTick + int24(int256(i)), maxCollateralIn: type(uint128).max
            });
        }
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: debtIsToken0, loanParams: loans, owner: _borrower, to: _borrower, callbackData: ""
        });
        uint256 debtHeld = _token(debtIsToken0).balanceOf(_borrower);
        uint256 collateralHeld = _token(!debtIsToken0).balanceOf(_borrower);
        uint256 pot = _feePot(!debtIsToken0);

        vm.prank(_borrower);
        (LoanId[] memory loanIds, uint128 collateral) = _pair.borrowTracked(params);

        assertEq(loanIds.length, LOANS, "the batch opens every loan");
        assertEq(_token(debtIsToken0).balanceOf(_borrower) - debtHeld, LOANS * LOAN, "and pays them in one transfer");
        assertEq(
            collateralHeld - _token(!debtIsToken0).balanceOf(_borrower),
            uint256(collateral) + _feePot(!debtIsToken0) - pot,
            "for one pull of the collateral and the loan fee"
        );
        _check("after a batch of loans");
    }

    function _assertSupplyEntersAndExits(bool isToken0) internal {
        uint256 held = _token(isToken0).balanceOf(_lender);

        vm.prank(_lender);
        (uint128 shares, uint128 booked) = _pair.lendAssets(isToken0, SUPPLY, address(0));
        assertEq(booked, SUPPLY, "the deposit is booked whole");
        assertEq(held - _token(isToken0).balanceOf(_lender), SUPPLY, "and pulled from the lender");

        vm.prank(_lender);
        (uint256 withdrawn,) = _pair.unlendShares(isToken0, shares, address(0));
        assertEq(withdrawn, SUPPLY, "the exit pays the supply");
        assertEq(_token(isToken0).balanceOf(_lender), held, "back to the lender");
        _check("after a supply and its exit");
    }

    function _assertFlashRoundTrips(bool isToken0) internal {
        ForceApprovingFlashBorrower flashBorrower = new ForceApprovingFlashBorrower();
        address token = address(_token(isToken0));
        uint256 held = _token(isToken0).balanceOf(address(_pair));

        vm.expectEmit(true, true, true, true, address(_pair));
        emit IUniPoolPairCore.FlashLoan(address(flashBorrower), token, FLASH, 0);
        flashBorrower.flash(_v(), token, FLASH);

        assertEq(_token(isToken0).balanceOf(address(_pair)), held, "the flash was repaid in full");
        assertEq(_token(isToken0).balanceOf(address(flashBorrower)), 0, "and the borrower kept nothing");
    }

    function _assertFeePotIsPaid(bool isToken0) internal {
        _swap(_taker, !isToken0, isToken0 ? 2000e18 : 1000e18);
        uint256 pot = _v().getRealizedFeeReserve(isToken0);
        assertGt(pot, 0, "the swap realized a protocol fee on its input side");
        uint256 held = _token(isToken0).balanceOf(_feeCollector);

        _pair.distributeProtocolFees();

        assertEq(_token(isToken0).balanceOf(_feeCollector) - held, pot, "the collector is paid the pot");
        _check("after a fee payout");
    }

    function _assertSurplusIsSkimmed(bool isToken0) internal {
        _token(isToken0).mint(address(_pair), DONATION);

        vm.expectEmit(true, true, true, true, address(_pair));
        emit IUniPoolPairCore.SurplusSkimmed(isToken0, _payee, DONATION);
        uint256 skimmed = _factory.skimSurplus(_v(), isToken0, _payee, type(uint256).max);

        assertEq(skimmed, DONATION, "the skim takes the ownerless surplus");
        assertEq(_token(isToken0).balanceOf(_payee), DONATION, "and pays it to the named recipient");
        _check("after a surplus skim");
    }

    function _feePot(bool isToken0) internal view returns (uint256 pot_) {
        (uint256 pot0, uint256 pot1) = _v().getAccumulatedProtocolFees();
        pot_ = isToken0 ? pot0 : pot1;
    }
}

contract UniPoolPairMissingReturnTokenTest is UniPoolPairMissingReturnTokenDoors {
    function _modelIsToken0() internal pure override returns (bool isToken0_) {
        isToken0_ = true;
    }
}

contract UniPoolPairMissingReturnTokenOnToken1Test is UniPoolPairMissingReturnTokenDoors {
    function _modelIsToken0() internal pure override returns (bool isToken0_) {
        isToken0_ = false;
    }
}
