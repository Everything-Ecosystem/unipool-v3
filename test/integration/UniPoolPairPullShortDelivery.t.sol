// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderPlacement,
    RepayParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { FeeOnTransferToken } from "./UniPoolPairFlash.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairPullShortDeliveryTest is Test, IUniPoolPairRepayCallback {
    uint256 internal constant WAD = 1e18;
    uint128 internal constant AMOUNT = 1000e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal borrower = address(0xB0B0);

    FeeOnTransferToken internal token0;
    FeeOnTransferToken internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    TickGrid internal tickGrid;

    uint256 internal callbackShortfall;

    function setUp() public {
        FeeOnTransferToken a = new FeeOnTransferToken();
        FeeOnTransferToken b = new FeeOnTransferToken();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), OnePercentGrid.TIER, 2_000_000e18, 1_000_000e18, lp
        );
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        tickGrid = TickMath._buildGrid(lnBase, rangeSize);
        _fund(maker);
        _fund(borrower);
        _fund(address(this));
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ =
            interfaceId == type(IUniPoolPairRepayCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address, bytes calldata) external {
        token.transfer(msg.sender, amount - callbackShortfall);
    }

    function test_placeLiquidity_token0PullOneWeiShortRevertsInsufficientPayment() public {
        _assertDepositPullIsExact(true);
    }

    function test_placeLiquidity_token1PullOneWeiShortRevertsInsufficientPayment() public {
        _assertDepositPullIsExact(false);
    }

    function test_placeOrders_token0TotalPulledOneWeiShortRevertsInsufficientPayment() public {
        _assertBatchPullIsExact(true);
    }

    function test_placeOrders_token1TotalPulledOneWeiShortRevertsInsufficientPayment() public {
        _assertBatchPullIsExact(false);
    }

    function test_placeOrder_token0PullOneWeiShortRevertsInsufficientPayment() public {
        _assertOrderPullIsExact(true);
    }

    function test_placeOrder_token1PullOneWeiShortRevertsInsufficientPayment() public {
        _assertOrderPullIsExact(false);
    }

    function test_lendShares_pullOneWeiShortRevertsInsufficientPayment() public {
        _assertLendPullIsExact(true, true);
        _assertLendPullIsExact(false, true);
    }

    function test_lendAssets_pullOneWeiShortRevertsInsufficientPayment() public {
        _assertLendPullIsExact(true, false);
        _assertLendPullIsExact(false, false);
    }

    function test_repay_token1DebtCallbackPayingOneWeiShortRevertsInsufficientPayment() public {
        _assertCallbackRepayIsExact(false);
    }

    function test_repay_token0DebtCallbackPayingOneWeiShortRevertsInsufficientPayment() public {
        _assertCallbackRepayIsExact(true);
    }

    function test_repay_token1DebtPulledOneWeiShortRevertsInsufficientPayment() public {
        _assertPulledRepayIsExact(false);
    }

    function test_repay_token0DebtPulledOneWeiShortRevertsInsufficientPayment() public {
        _assertPulledRepayIsExact(true);
    }

    function _assertDepositPullIsExact(bool isToken0) internal {
        int24 tick = _restingTick(isToken0);
        (uint128 amount0, uint128 amount1) = isToken0 ? (AMOUNT, uint128(0)) : (uint128(0), AMOUNT);
        _deliverOneWeiShort(isToken0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.placeLiquidity(tick, amount0, amount1, 0, address(0));

        _deliverInFull(isToken0);
        vm.prank(maker);
        (uint128 shares, uint128 pulled0, uint128 pulled1) = pair.placeLiquidity(tick, amount0, amount1, 0, address(0));
        assertGt(shares, 0, "the same deposit mints once the token delivers in full");
        assertEq(pulled0 + pulled1, AMOUNT, "the whole offer was pulled");
    }

    function _assertBatchPullIsExact(bool shortIsToken0) internal {
        OrderPlacement[] memory entries = new OrderPlacement[](4);
        entries[0] = _order(true, _restingTick(true), AMOUNT);
        entries[1] = _deposit(_restingTick(true) - 1, AMOUNT, 0);
        entries[2] = _order(false, _restingTick(false), AMOUNT);
        entries[3] = _deposit(_restingTick(false) + 1, 0, AMOUNT);
        _deliverOneWeiShort(shortIsToken0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.placeOrders(entries, address(0));

        _deliverInFull(shortIsToken0);
        uint256 nextBefore = IUniPoolPair(address(pair)).getNextOrderId();
        vm.prank(maker);
        pair.placeOrders(entries, address(0));
        assertEq(IUniPoolPair(address(pair)).getNextOrderId(), nextBefore + 2, "the same batch books both orders");
    }

    function _assertOrderPullIsExact(bool isToken0) internal {
        int24 tick = _restingTick(isToken0);
        _deliverOneWeiShort(isToken0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.placeOrder(isToken0, tick, AMOUNT, false, address(0));

        _deliverInFull(isToken0);
        vm.prank(maker);
        (, uint128 rested,) = pair.placeOrder(isToken0, tick, AMOUNT, false, address(0));
        assertEq(rested, AMOUNT, "the same order rests once the token delivers in full");
    }

    function _assertLendPullIsExact(bool isToken0, bool byShares) internal {
        _deliverOneWeiShort(isToken0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        _lend(isToken0, byShares);

        _deliverInFull(isToken0);
        uint256 balanceBefore = _token(isToken0).balanceOf(address(pair));
        vm.prank(maker);
        _lend(isToken0, byShares);
        assertGt(_token(isToken0).balanceOf(address(pair)), balanceBefore, "the same deposit is taken in full");
    }

    function _assertCallbackRepayIsExact(bool debtIsToken0) internal {
        RepayParams memory params = _repayInFull(_openLoan(address(this), debtIsToken0));
        callbackShortfall = 1;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.repay(params);

        callbackShortfall = 0;
        (bool success, uint256 remaining) = pair.repay(params);
        assertTrue(success, "the callback paying in full repays the loan");
        assertEq(remaining, 0, "the loan is closed");
    }

    function _assertPulledRepayIsExact(bool debtIsToken0) internal {
        RepayParams memory params = _repayInFull(_openLoan(borrower, debtIsToken0));
        _deliverOneWeiShort(debtIsToken0);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.repay(params);

        _deliverInFull(debtIsToken0);
        vm.prank(borrower);
        (bool success, uint256 remaining) = pair.repay(params);
        assertTrue(success, "the token delivering in full repays the loan");
        assertEq(remaining, 0, "the loan is closed");
    }

    function _lend(bool isToken0, bool byShares) internal {
        if (byShares) pair.lendShares(isToken0, AMOUNT, address(0));
        else pair.lendAssets(isToken0, AMOUNT, address(0));
    }

    function _openLoan(address who, bool debtIsToken0) internal returns (LoanId loanId_) {
        pair.updateState();
        BorrowParams memory params = BorrowParams({
            isToken0: debtIsToken0,
            loanParams: LoanParams({
                amountOut: AMOUNT, liquidationTick: _liquidationTick(debtIsToken0), maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        vm.prank(who);
        (loanId_,) = pair.borrowTracked(params);
    }

    function _liquidationTick(bool debtIsToken0) internal view returns (int24 tick_) {
        IUniPoolPair views = IUniPoolPair(address(pair));
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        uint256 price = debtIsToken0 ? reserve1 * WAD / reserve0 : reserve0 * WAD / reserve1;
        uint256 multiplier = debtIsToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1();
        tick_ = views.calcTickAtPrice(price, multiplier, views.previewYieldAccumulator(debtIsToken0), true)
            + views.getTickBuffer() + 1;
    }

    function _repayInFull(LoanId loanId) internal view returns (RepayParams memory params_) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        params_ = RepayParams({
            loanId: loanId,
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }

    function _token(bool isToken0) internal view returns (FeeOnTransferToken token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _deliverOneWeiShort(bool isToken0) internal {
        _token(isToken0).setParams(10_000, 1);
    }

    function _deliverInFull(bool isToken0) internal {
        _token(isToken0).setParams(0, 0);
    }

    function _restingTick(bool isToken0) internal view returns (int24 tick_) {
        int24 spotTick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, tickGrid);
        tick_ = isToken0 ? spotTick - 5 : spotTick + 5;
    }

    function _fund(address who) internal {
        token0.mint(who, 10_000_000e18);
        token1.mint(who, 10_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _order(bool isToken0, int24 tick, uint128 amount) internal pure returns (OrderPlacement memory entry_) {
        entry_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: isToken0,
            isLent: false,
            tick: tick,
            inputAmount: amount,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    function _deposit(int24 tick, uint128 amount0Max, uint128 amount1Max)
        internal
        pure
        returns (OrderPlacement memory entry_)
    {
        entry_ = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: amount0Max,
            amount1Max: amount1Max,
            minShares: 0
        });
    }
}
