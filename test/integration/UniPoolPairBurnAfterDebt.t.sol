// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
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
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockMorpho } from "./UniPoolRouter/utils/Mocks.sol";
import { UniPoolRouterFixture } from "./UniPoolRouter/utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;

contract OneTransactionCaller is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function borrowThenBurn(BorrowParams calldata params, uint256 lpAmount) external {
        PAIR.borrow(params);
        burn(lpAmount);
    }

    function borrowMultipleThenBurn(BorrowMultipleParams calldata params, uint256 lpAmount) external {
        PAIR.borrow(params);
        burn(lpAmount);
    }

    function borrowRepayThenBurn(BorrowParams calldata params, uint256 lpAmount) external {
        (LoanId loanId,, bytes memory batch) = PAIR.borrow(params);
        PAIR.repay(
            RepayParams({
                loanId: loanId,
                amount: params.loanParams.amountOut,
                to: address(this),
                deadline: uint40(block.timestamp),
                requireCash: false,
                callbackData: ""
            }),
            batch
        );
        burn(lpAmount);
    }

    function borrowThenHandOverTheBurn(BorrowParams calldata params, OneTransactionCaller burner, uint256 lpAmount)
        external
    {
        PAIR.borrow(params);
        IERC20(PAIR.getLPToken()).transfer(address(burner), lpAmount);
        burner.burn(lpAmount);
    }

    function borrowThenBurnThroughExecuteFor(BorrowParams calldata params, uint256 lpAmount) external {
        PAIR.borrow(params);
        Action[] memory actions = new Action[](1);
        actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.BURN), data: abi.encode(lpAmount, address(this)) });
        PAIR.executeFor(
            address(this),
            Delegation({
                actions: actions, executor: address(0), nonce: 0, deadline: uint40(block.timestamp), reusable: false
            }),
            "",
            new bytes[](0)
        );
    }

    function borrowOnAnotherPairThenBurn(IUniPoolPair other, BorrowParams calldata params, uint256 lpAmount) external {
        (IERC20 otherToken0, IERC20 otherToken1) = other.getTokens();
        otherToken0.approve(address(other), type(uint256).max);
        otherToken1.approve(address(other), type(uint256).max);
        other.borrow(params);
        burn(lpAmount);
    }

    function burnThenBorrow(uint256 lpAmount, BorrowParams calldata params) external {
        burn(lpAmount);
        PAIR.borrow(params);
    }

    function repayThenBurn(RepayParams calldata params, bytes calldata batch, uint256 lpAmount) external {
        PAIR.repay(params, batch);
        burn(lpAmount);
    }

    function moveThenBurn(MoveLoanTickParams calldata params, bytes calldata batch, uint256 lpAmount) external {
        PAIR.moveLoanTick(params, batch);
        burn(lpAmount);
    }

    function mintLendSwapThenBurn(uint256 mintFactor, uint128 lent, uint128 swapIn) external {
        (uint256 basis0, uint256 basis1) = PAIR.previewMintBasis();
        uint256 minted = PAIR.mint(uint128(basis0 * mintFactor), uint128(basis1 * mintFactor), address(this), "");
        PAIR.lendAssets(true, lent, address(this));
        PAIR.swap(
            SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" })
        );
        burn(minted);
    }

    function placeLentOrderThenBurn(int24 tick, uint128 amount, uint256 lpAmount) external {
        PAIR.placeOrder(false, tick, amount, true, address(this));
        burn(lpAmount);
    }

    function fillTickThenBurn(FillTickParams calldata params, uint256 lpAmount) external returns (uint128 filled_) {
        (filled_,) = PAIR.fillTick(params);
        burn(lpAmount);
    }

    function flashLoanThatMintsAndBurns(uint256 amount) external {
        (, IERC20 token1) = PAIR.getTokens();
        PAIR.flashLoan(address(token1), amount, "");
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata) external {
        (uint256 basis0, uint256 basis1) = PAIR.previewMintBasis();
        burn(PAIR.mint(uint128(basis0), uint128(basis1), address(this), ""));
    }

    function burn(uint256 lpAmount) public {
        PAIR.burn(lpAmount, address(this));
    }
}

abstract contract UniPoolPairBurnAfterDebtFixture is UniPoolRouterFixture {
    uint128 internal constant LOAN = 10_000e18;
    uint128 internal constant COLLATERAL = 5_000_000e18;

    IERC20 internal lpToken;
    uint256 internal lpBurn;

    function setUp() public virtual override {
        super.setUp();
        lpToken = lpOf(address(pair));
        lpBurn = lpToken.balanceOf(lp) / 20;
        token1.mint(lp, COLLATERAL);
        vm.prank(lp);
        token1.approve(address(pair), type(uint256).max);
    }

    function _openLoanAs(address owner, int16 margin) internal returns (LoanId loanId_) {
        BorrowParams memory params = _buildToken0Borrow(owner, LOAN, margin);
        vm.prank(owner);
        (loanId_,) = IUniPoolPair(address(pair)).borrowTracked(params);
    }

    function _assertNotShort() internal view {
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }
}

contract UniPoolPairBurnAfterDebtTransactionBoundaryTest is UniPoolPairBurnAfterDebtFixture {
    /// forge-config: default.isolate = false
    function test_burn_afterABorrowInAnEarlierCallOfTheSameTransaction_reverts() public {
        _openLoanAs(lp, 40);
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        pair.burn(lpBurn, lp);

        assertEq(lpToken.balanceOf(lp), heldBefore, "nothing burned");
        _assertNotShort();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_inATransactionOfItsOwnAfterABorrowOfTheSameBlock_passes() public {
        uint256 blockBefore = vm.getBlockNumber();
        _openLoanAs(lp, 40);
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        pair.burn(lpBurn, lp);

        assertEq(vm.getBlockNumber(), blockBefore, "both transactions are in one block");
        assertEq(lpToken.balanceOf(lp), heldBefore - lpBurn, "the burn went through");
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), LOAN, "the loan stays open");
        _assertNotShort();
    }
}

abstract contract UniPoolPairBurnAfterDebtTest is UniPoolPairBurnAfterDebtFixture {
    int16 internal constant CALLER_LOAN_MARGIN = 60;
    int16 internal constant LP_LOAN_MARGIN = 70;
    int16 internal constant MOVE = 20;
    int24 internal constant ORDER_DISTANCE = 10;

    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant BORROW_ALLOW_REVERT =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE) | uint8(Commands.FLAG_ALLOW_REVERT)));
    bytes internal constant ADD = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
    bytes internal constant REMOVE = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    OneTransactionCaller internal caller;
    OneTransactionCaller internal burner;
    LoanId internal callerLoan;
    LoanId internal lpLoan;
    uint256 internal lpSupply;
    uint256 internal borrowedAtSetUp;

    function setUp() public override {
        super.setUp();
        caller = new OneTransactionCaller(IUniPoolPair(address(pair)));
        burner = new OneTransactionCaller(IUniPoolPair(address(pair)));
        vm.startPrank(lp);
        lpToken.transfer(address(caller), lpToken.balanceOf(lp) / 2);
        token1.approve(address(router), type(uint256).max);
        lpToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
        token0.mint(address(caller), COLLATERAL);
        token1.mint(address(caller), COLLATERAL);
        callerLoan = _openLoanAs(address(caller), CALLER_LOAN_MARGIN);
        lpLoan = _openLoanAs(lp, LP_LOAN_MARGIN);
        lpSupply = lpToken.totalSupply();
        borrowedAtSetUp = IUniPoolPair(address(pair)).getTotalBorrowed0();
    }

    function test_burn_afterABorrowInTheSameTransaction_reverts() public {
        BorrowParams memory params = _buildToken0Borrow(address(caller), LOAN, 40);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        caller.borrowThenBurn(params, lpBurn);

        _assertUntouched();
    }

    function test_burn_afterALoneLoanBorrowMultipleInTheSameTransaction_reverts() public {
        BorrowMultipleParams memory params = _borrowMultiple(address(caller), 1);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        caller.borrowMultipleThenBurn(params, lpBurn);

        _assertUntouched();
    }

    function test_burn_afterABatchBorrowMultipleInTheSameTransaction_reverts() public {
        BorrowMultipleParams memory params = _borrowMultiple(address(caller), 3);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        caller.borrowMultipleThenBurn(params, lpBurn);

        _assertUntouched();
    }

    function test_burn_afterABorrowRepaidInFullInTheSameTransaction_reverts() public {
        BorrowParams memory params = _buildToken0Borrow(address(caller), LOAN, 40);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        caller.borrowRepayThenBurn(params, lpBurn);

        _assertUntouched();
    }

    function test_burn_byAnotherAddressTheLpWasHandedToAfterABorrow_reverts() public {
        BorrowParams memory params = _buildToken0Borrow(address(caller), LOAN, 40);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        caller.borrowThenHandOverTheBurn(params, burner, lpBurn);

        assertEq(lpToken.balanceOf(address(burner)), 0, "the hand-over rolled back with the refused burn");
        _assertUntouched();
    }

    function test_executeFor_burnAfterABorrowInTheSameTransaction_reverts() public {
        BorrowParams memory params = _buildToken0Borrow(address(caller), LOAN, 40);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        caller.borrowThenBurnThroughExecuteFor(params, lpBurn);

        _assertUntouched();
    }

    function test_burn_afterAMoveLoanTickDownInTheSameTransaction_reverts() public {
        _assertMoveThenBurnReverts(-MOVE);
    }

    function test_burn_afterAMoveLoanTickUpInTheSameTransaction_reverts() public {
        _assertMoveThenBurnReverts(MOVE);
    }

    function test_executeFor_moveLoanTickThenBurn_reverts() public {
        int24 opened = IUniPoolPair(address(pair)).getLoan(lpLoan).tick;
        Delegation memory delegation = _selfDelegation(_moveAction(lpLoan, opened - MOVE), _burnAction(lpBurn));
        bytes[] memory batches = LoanBook.batchesFor(address(pair), delegation);
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        pair.executeFor(lp, delegation, "", batches);

        assertEq(lpToken.balanceOf(lp), heldBefore, "nothing burned");
        assertEq(IUniPoolPair(address(pair)).getLoan(lpLoan).tick, opened, "the loan did not move");
        _assertNotShort();
    }

    function test_executeFor_burnThenMoveLoanTick_passes() public {
        int24 destination = IUniPoolPair(address(pair)).getLoan(lpLoan).tick - MOVE;
        Delegation memory delegation = _selfDelegation(_burnAction(lpBurn), _moveAction(lpLoan, destination));
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        IUniPoolPair(address(pair)).executeFor(lp, delegation, "");

        assertEq(lpToken.balanceOf(lp), heldBefore - lpBurn, "the burn went through");
        assertEq(IUniPoolPair(address(pair)).getLoan(lpLoan).tick, destination, "the loan moved after it");
        _assertNotShort();
    }

    function test_executeFor_transferLoanThenBurn_passes() public {
        Action memory transfer = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(lpLoan, address(burner))
        });
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        IUniPoolPair(address(pair)).executeFor(lp, _selfDelegation(transfer, _burnAction(lpBurn)), "");

        assertEq(IUniPoolPair(address(pair)).getLoan(lpLoan).owner, address(burner), "the loan changed hands");
        assertEq(lpToken.balanceOf(lp), heldBefore - lpBurn, "the burn went through");
        _assertNotShort();
    }

    function test_executeFor_lendCollateralThenBurn_passes() public {
        Action memory lendCollateral =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(lpLoan) });
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        IUniPoolPair(address(pair)).executeFor(lp, _selfDelegation(lendCollateral, _burnAction(lpBurn)), "");

        assertTrue(IUniPoolPair(address(pair)).getLoan(lpLoan).isLent, "the collateral is lent");
        assertEq(lpToken.balanceOf(lp), heldBefore - lpBurn, "the burn went through");
        _assertNotShort();
    }

    function test_burn_inTheTransactionAfterTheBorrowOne_passes() public {
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        caller.burn(lpBurn);

        assertEq(lpToken.balanceOf(address(caller)), heldBefore - lpBurn, "the burn went through");
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), borrowedAtSetUp, "the loans stay open");
        _assertNotShort();
    }

    function test_burn_afterARepayOfALoanOpenedInAnEarlierTransaction_passes() public {
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        caller.repayThenBurn(
            RepayParams({
                loanId: callerLoan,
                amount: LOAN,
                to: address(caller),
                deadline: uint40(vm.getBlockTimestamp()),
                requireCash: false,
                callbackData: ""
            }),
            LoanBook.batchOf(address(pair), callerLoan),
            lpBurn
        );

        assertEq(lpToken.balanceOf(address(caller)), heldBefore - lpBurn, "the burn went through");
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), borrowedAtSetUp - LOAN, "the loan is repaid");
        _assertNotShort();
    }

    function test_burn_afterABorrowOnAnotherPairInTheSameTransaction_passes() public {
        tokenC.mint(address(caller), COLLATERAL);
        BorrowParams memory params = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: LOAN / 2,
                liquidationTick: _otherPairToken0LiquidationTick(40),
                maxCollateralIn: type(uint128).max
            }),
            owner: address(caller),
            to: address(caller),
            callbackData: ""
        });
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        caller.borrowOnAnotherPairThenBurn(pairBC, params, lpBurn);

        assertEq(lpToken.balanceOf(address(caller)), heldBefore - lpBurn, "this pair's burn went through");
        assertEq(pairBC.getTotalBorrowed0(), LOAN / 2, "the other pair holds the loan");
        _assertNotShort();
        (IERC20 otherToken0, IERC20 otherToken1) = pairBC.getTokens();
        _assertPairNotShort(pairBC, otherToken0, true, "other pair token0");
        _assertPairNotShort(pairBC, otherToken1, false, "other pair token1");
    }

    function test_burn_thenBorrowInTheSameTransaction_passes() public {
        BorrowParams memory params = _buildToken0Borrow(address(caller), LOAN, 40);
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        caller.burnThenBorrow(lpBurn, params);

        assertEq(lpToken.balanceOf(address(caller)), heldBefore - lpBurn, "the burn went through");
        assertEq(
            IUniPoolPair(address(pair)).getTotalBorrowed0(), borrowedAtSetUp + LOAN, "the borrow after it went through"
        );
        _assertNotShort();
    }

    function test_burn_afterAMintALendAndASwapInTheSameTransaction_passes() public {
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        caller.mintLendSwapThenBurn(1, LOAN, LOAN);

        assertEq(lpToken.balanceOf(address(caller)), heldBefore, "the minted LP left in the same transaction");
        _assertNotShort();
    }

    function test_burn_afterALentOrderPlacementInTheSameTransaction_passes() public {
        int24 tick = _tickAboveTheSpot(ORDER_DISTANCE);
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, false);
        uint128 amount = uint128(FixedPointMathLib.min(onTick, inRange) / 2);
        (,,, uint128 lentBefore,,) = IUniPoolPair(address(pair)).getSideLedger(false);
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        caller.placeLentOrderThenBurn(tick, amount, lpBurn);

        (,,, uint128 lentAfter,,) = IUniPoolPair(address(pair)).getSideLedger(false);
        assertEq(lentAfter, lentBefore + amount, "the lent order rests");
        assertEq(lpToken.balanceOf(address(caller)), heldBefore - lpBurn, "the burn went through");
        _assertNotShort();
    }

    function test_burn_afterAFillTickInTheSameTransaction_passes() public {
        int24 tick = _tickAboveTheSpot(ORDER_DISTANCE);
        vm.prank(lp);
        pair.placeOrder(false, tick, LOAN, false, lp);
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        uint128 filled = caller.fillTickThenBurn(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: LOAN, amountOut: 0, to: address(caller) }),
            lpBurn
        );

        assertGt(filled, 0, "the fill went through");
        assertEq(lpToken.balanceOf(address(caller)), heldBefore - lpBurn, "the burn went through");
        _assertNotShort();
    }

    function test_burn_insideAFlashLoanThatMintedWithoutABorrow_passes() public {
        uint256 heldBefore = lpToken.balanceOf(address(caller));
        uint256 supplyBefore = lpToken.totalSupply();

        caller.flashLoanThatMintsAndBurns(LOAN);

        assertEq(lpToken.balanceOf(address(caller)), heldBefore, "the LP minted under the flash left with it");
        assertEq(lpToken.totalSupply(), supplyBefore, "and nothing else was minted or burned");
        _assertNotShort();
    }

    function test_routerExecute_borrowMultipleThenRemoveLiquidity_reverts() public {
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _routerBorrowInput(IUniPoolModule.PaymentType.TransferFrom, ActionConstants.MSG_SENDER);
        inputs[1] = _routerRemoveInput(lpBurn, IUniPoolModule.PaymentType.TransferFrom, ActionConstants.MSG_SENDER);
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        router.execute(abi.encodePacked(BORROW, REMOVE), inputs);

        assertEq(lpToken.balanceOf(lp), heldBefore, "nothing burned");
        _assertUntouched();
    }

    function test_routerExecute_removeLiquidityThenBorrowMultiple_passes() public {
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _routerRemoveInput(lpBurn, IUniPoolModule.PaymentType.TransferFrom, ActionConstants.MSG_SENDER);
        inputs[1] = _routerBorrowInput(IUniPoolModule.PaymentType.TransferFrom, ActionConstants.MSG_SENDER);
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        LoanBook.routerExecute(router, abi.encodePacked(REMOVE, BORROW), inputs);

        assertEq(lpToken.balanceOf(lp), heldBefore - lpBurn, "the burn went through");
        assertEq(
            IUniPoolPair(address(pair)).getTotalBorrowed0(), borrowedAtSetUp + LOAN, "the borrow after it went through"
        );
        _assertNotShort();
    }

    function test_routerExecute_allowRevertBorrowRefusedOnSlippageAfterItBookedThenRemoveLiquidity_passes() public {
        BorrowMultipleParams memory refused = _borrowMultiple(lp, 1);
        refused.loanParams[0].maxCollateralIn = 1;
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector);
        pair.borrow(refused);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _routerBorrowAt(
            refused.loanParams[0].liquidationTick,
            1,
            IUniPoolModule.PaymentType.TransferFrom,
            ActionConstants.MSG_SENDER
        );
        inputs[1] = _routerRemoveInput(lpBurn, IUniPoolModule.PaymentType.TransferFrom, ActionConstants.MSG_SENDER);
        uint256 heldBefore = lpToken.balanceOf(lp);

        vm.prank(lp);
        LoanBook.routerExecute(router, abi.encodePacked(BORROW_ALLOW_REVERT, REMOVE), inputs);

        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), borrowedAtSetUp, "the refused borrow booked nothing");
        assertEq(lpToken.balanceOf(lp), heldBefore - lpBurn, "the burn went through");
        _assertNotShort();
    }

    function test_routerExecute_morphoFlashedMintThenBorrowThenRemoveLiquidity_reverts() public {
        MockMorpho morpho = new MockMorpho();
        router.setMorpho(address(morpho));
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        (uint256 mint0, uint256 flashed1) = (basis0 * 5, basis1 * 5);
        token1.mint(address(morpho), flashed1);
        address attacker = makeAddr("attacker");
        token0.mint(attacker, mint0);
        token1.mint(attacker, COLLATERAL);
        vm.startPrank(attacker);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();

        bytes[] memory sub = new bytes[](3);
        sub[0] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                amountADesired: mint0,
                amountBDesired: flashed1,
                amountAMin: 0,
                amountBMin: 0,
                vrAMaxDelta: 1e18,
                vrBMaxDelta: 1e18,
                to: ActionConstants.ADDRESS_THIS
            }),
            IUniPoolModule.PaymentType.Transfer
        );
        sub[1] = _routerBorrowInput(IUniPoolModule.PaymentType.Transfer, ActionConstants.ADDRESS_THIS);
        sub[2] = _routerRemoveInput(
            ActionConstants.CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer, ActionConstants.ADDRESS_THIS
        );
        bytes[] memory outer = new bytes[](5);
        outer[0] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(mint0));
        outer[1] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(COLLATERAL));
        outer[2] = abi.encode(address(morpho), address(token1), flashed1, abi.encodePacked(ADD, BORROW, REMOVE), sub);
        outer[3] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        outer[4] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));

        vm.prank(attacker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        router.execute(abi.encodePacked(PULL, PULL, FLASH, SWEEP, SWEEP), outer);

        assertEq(token1.balanceOf(address(morpho)), flashed1, "the flash never left Morpho");
        assertEq(token0.balanceOf(attacker), mint0, "the attacker kept his token0");
        _assertUntouched();
    }

    function _assertMoveThenBurnReverts(int16 move) internal {
        int24 opened = IUniPoolPair(address(pair)).getLoan(callerLoan).tick;
        uint256 heldBefore = lpToken.balanceOf(address(caller));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector);
        caller.moveThenBurn(_moveParams(callerLoan, opened + move), LoanBook.batchOf(address(pair), callerLoan), lpBurn);

        assertEq(IUniPoolPair(address(pair)).getLoan(callerLoan).tick, opened, "the loan did not move");
        assertEq(lpToken.balanceOf(address(caller)), heldBefore, "nothing burned");

        caller.burn(lpBurn);

        assertEq(lpToken.balanceOf(address(caller)), heldBefore - lpBurn, "the refused move left no residue");
        _assertNotShort();
    }

    function _assertUntouched() internal view {
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), borrowedAtSetUp, "no loan was booked");
        assertEq(lpToken.totalSupply(), lpSupply, "no LP was burned or minted");
        _assertNotShort();
    }

    function _borrowMultiple(address owner, uint256 loans) internal returns (BorrowMultipleParams memory params_) {
        int24 tick = _buildToken0Borrow(owner, LOAN, 40).loanParams.liquidationTick;
        LoanParams[] memory loanParams = new LoanParams[](loans);
        for (uint256 i; i < loans; ++i) {
            loanParams[i] = LoanParams({
                amountOut: LOAN, liquidationTick: tick + int24(int256(i)), maxCollateralIn: type(uint128).max
            });
        }
        params_ =
            BorrowMultipleParams({ isToken0: true, loanParams: loanParams, owner: owner, to: owner, callbackData: "" });
    }

    function _otherPairToken0LiquidationTick(int16 margin) internal returns (int24 tick_) {
        pairBC.updateState();
        (, uint256 priceSell) = pairBC.getPriceBand();
        tick_ = pairBC.calcTickAtPrice(
            1e36 / priceSell, pairBC.getInterestMultiplier0(), pairBC.previewYieldAccumulator(true), true
        ) + pairBC.getTickBuffer() + margin;
    }

    function _tickAboveTheSpot(int24 ticks) internal view returns (int24 tick_) {
        (uint64 lnBase,,, uint16 rangeSize) = IUniPoolPair(address(pair)).getTickGrid();
        (uint256 priceBuy,) = IUniPoolPair(address(pair)).getPriceBand();
        tick_ =
            TickMath._calcTickAtPrice(priceBuy, TickMath.Rounding.Up, TickMath._buildGrid(lnBase, rangeSize)) + ticks;
    }

    function _moveParams(LoanId loanId, int24 tick) internal pure returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
    }

    function _moveAction(LoanId loanId, int24 tick) internal pure returns (Action memory action_) {
        action_ = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(_moveParams(loanId, tick))
        });
    }

    function _burnAction(uint256 lpAmount) internal view returns (Action memory action_) {
        action_ = Action({ kind: uint8(IUniPoolPairCore.ActionKind.BURN), data: abi.encode(lpAmount, lp) });
    }

    function _selfDelegation(Action memory first, Action memory second)
        internal
        view
        returns (Delegation memory delegation_)
    {
        Action[] memory actions = new Action[](2);
        (actions[0], actions[1]) = (first, second);
        delegation_ = Delegation({
            actions: actions, executor: address(0), nonce: 0, deadline: uint40(vm.getBlockTimestamp()), reusable: false
        });
    }

    function _routerBorrowInput(IUniPoolModule.PaymentType payment, address to) internal returns (bytes memory input_) {
        input_ = _routerBorrowAt(
            _buildToken0Borrow(lp, LOAN, 40).loanParams.liquidationTick, type(uint128).max, payment, to
        );
    }

    function _routerBorrowAt(int24 tick, uint128 maxCollateralIn, IUniPoolModule.PaymentType payment, address to)
        internal
        view
        returns (bytes memory input_)
    {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({ amountOut: LOAN, liquidationTick: tick, maxCollateralIn: maxCollateralIn });
        input_ = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: true, loanParams: loanParams, owner: ActionConstants.MSG_SENDER, to: to, callbackData: ""
            }),
            payment
        );
    }

    function _routerRemoveInput(uint256 liquidity, IUniPoolModule.PaymentType payment, address to)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                liquidity: liquidity,
                amountAMin: 0,
                amountBMin: 0,
                to: to
            }),
            payment
        );
    }
}

contract UniPoolPairBurnAfterDebtCurveModelTest is UniPoolPairBurnAfterDebtTest { }
