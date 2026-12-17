// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { stdError } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanParams,
    RepayParams
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { MockAggregator } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolRouterFlashRecipesTest is UniPoolRouterFixture {
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant ENSO_SWAP = abi.encodePacked(bytes1(uint8(Commands.ENSO_SWAP)));
    bytes internal constant NORDSTERN_SWAP = abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)));
    bytes internal constant KYBER_SWAP = abi.encodePacked(bytes1(uint8(Commands.KYBER_SWAP)));

    uint128 internal constant DEBT = 10_000e18;
    uint128 internal constant MARGIN = 20_000e18;
    uint256 internal constant AGGREGATOR_OUT = 6000e18;
    uint256 internal constant COLLATERAL_FLASH = 10_000e18;

    IUniPoolPair internal pairAC;
    MockAggregator internal nordstern;
    MockAggregator internal kyber;

    address internal user;
    uint256 internal userKey;

    function setUp() public override {
        super.setUp();
        (user, userKey) = makeAddrAndKey("user");

        token0.mint(owner, 2_000_000e18);
        tokenC.mint(owner, 1_000_000e18);
        (pairAC,) = createOpenPair(factory, address(token0), address(tokenC), 10_000, 2_000_000e18, 1_000_000e18, lp);

        token0.mint(user, 1_000_000e18);
        token1.mint(user, 1_000_000e18);
        tokenC.mint(user, 1_000_000e18);
        vm.startPrank(user);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        tokenC.approve(address(permit2), type(uint256).max);
        vm.stopPrank();

        nordstern = new MockAggregator();
        router.setNordstern(address(nordstern));
        kyber = new MockAggregator();
        router.setKyber(address(kyber));
    }

    function test_flash_leverageOpenBorrowsAgainstTheSwappedFlash() public {
        int24 liquidationTick = _liquidationTick(IUniPoolPair(address(pair)), true, 40);
        uint256 userToken1Before = token1.balanceOf(user);

        bytes[] memory sub = new bytes[](2);
        sub[0] = _swapInput(DEBT, address(token0), address(token1));
        sub[1] = _borrowInput(address(pair), true, DEBT, liquidationTick);

        bytes[] memory outer = new bytes[](4);
        outer[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(MARGIN));
        outer[1] = abi.encode(address(pair), address(token0), uint256(DEBT), abi.encodePacked(SWAP_IN, BORROW), sub);
        outer[2] = _sweepInput(address(token0));
        outer[3] = _sweepInput(address(token1));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(user, address(pair), address(token0), DEBT);
        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(PULL, FLASH, SWEEP, SWEEP), outer);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the user owns the leveraged loan");
        LoanId loanId = OwnedLoans.ids(IUniPoolPair(address(pair)), user)[0];
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).amount, DEBT, "the loan is the borrowed size");
        assertLt(userToken1Before - token1.balanceOf(user), MARGIN, "only part of the margin was consumed");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_flash_leverageOpenBorrowsAgainstAnEnsoSwappedFlash() public {
        _leverageOpenWithAggregator(enso, ENSO_SWAP);
    }

    function test_flash_leverageOpenBorrowsAgainstANordsternSwappedFlash() public {
        _leverageOpenWithAggregator(nordstern, NORDSTERN_SWAP);
    }

    function test_flash_leverageOpenBorrowsAgainstAKyberSwappedFlash() public {
        _leverageOpenWithAggregator(kyber, KYBER_SWAP);
    }

    function test_flash_leverageOpenBorrowsFirst_topUpPullsExactlyWhatTheSwapLeftShort() public {
        int24 liquidationTick = _liquidationTick(IUniPoolPair(address(pair)), true, 40);
        bytes memory swapInput = _swapInput(DEBT, address(token0), address(token1));
        uint256 snapshot = vm.snapshotState();

        (uint256 margin, uint256 pairDelta) = _openBorrowFirst(SWAP_IN, swapInput, 0, MARGIN, liquidationTick);

        assertGt(margin, 0, "the swap does not fund the whole position");
        assertLt(margin, MARGIN, "the position costs less than the bound");
        assertEq(margin, pairDelta, "what left the wallet is what the pair kept: nothing round-tripped");

        vm.revertToState(snapshot);
        (uint256 marginExactPull,) = _openBorrowFirst(SWAP_IN, swapInput, margin, 0, liquidationTick);

        assertEq(marginExactPull, margin, "a pull of the exact margin leaves nothing to top up");

        vm.revertToState(snapshot);
        (uint256 marginShortPull,) = _openBorrowFirst(SWAP_IN, swapInput, margin - 1e18, 1e18, liquidationTick);

        assertEq(marginShortPull, margin, "the top-up takes what the pull left short, and nothing more");
    }

    function test_flash_leverageOpenBorrowsFirst_topUpAboveItsBound_revertsTheWholeBatch() public {
        int24 liquidationTick = _liquidationTick(IUniPoolPair(address(pair)), true, 40);
        bytes memory swapInput = _swapInput(DEBT, address(token0), address(token1));
        uint256 snapshot = vm.snapshotState();
        (uint256 margin,) = _openBorrowFirst(SWAP_IN, swapInput, 0, MARGIN, liquidationTick);
        vm.revertToState(snapshot);
        uint256 userBefore = token1.balanceOf(user);
        (bytes memory commands, bytes[] memory outer) =
            _borrowFirstBatch(SWAP_IN, swapInput, margin - 1e18, 1e18 - 1, liquidationTick);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterTopUpExceedsMax.selector, 1e18, 1e18 - 1));
        LoanBook.routerExecute(router, commands, outer);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 0, "no loan was opened");
        assertEq(token1.balanceOf(user), userBefore, "nothing left the wallet");
    }

    function test_flash_leverageOpenBorrowsFirst_onAnEnsoSwappedDebt_topUpPullsExactlyWhatTheSwapLeftShort() public {
        _openBorrowFirstWithAggregator(enso, ENSO_SWAP);
    }

    function test_flash_leverageOpenBorrowsFirst_onANordsternSwappedDebt_topUpPullsExactlyWhatTheSwapLeftShort()
        public
    {
        _openBorrowFirstWithAggregator(nordstern, NORDSTERN_SWAP);
    }

    function test_flash_leverageOpenBorrowsFirst_onAKyberSwappedDebt_topUpPullsExactlyWhatTheSwapLeftShort() public {
        _openBorrowFirstWithAggregator(kyber, KYBER_SWAP);
    }

    function test_flash_leverageCloseRepaysThroughASignedDelegation() public {
        LoanId loanId = _openLoan(user, DEBT, 40);
        uint128 collateral = IUniPoolPair(address(pair)).getLoan(loanId).collateral;
        uint256 userToken0Before = token0.balanceOf(user);

        Delegation memory delegation = _repayDelegation(loanId, DEBT, address(router), false);

        bytes[] memory sub = new bytes[](2);
        sub[0] = abi.encode(
            address(pair), delegation, _sign(userKey, delegation), LoanBook.batchesFor(address(pair), delegation)
        );
        sub[1] = _swapInput(collateral, address(token1), address(token0));

        bytes[] memory outer = new bytes[](3);
        outer[0] =
            abi.encode(address(pair), address(token0), uint256(DEBT), abi.encodePacked(EXECUTE_FOR, SWAP_IN), sub);
        outer[1] = _sweepInput(address(token0));
        outer[2] = _sweepInput(address(token1));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(user, address(pair), address(token0), DEBT);
        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), outer);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 0, "the loan is closed");
        assertGt(token0.balanceOf(user), userToken0Before, "the user keeps what the collateral bought");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_flash_leverageCloseRepaysThroughASignedDelegation_requireCash_withNordsternSwap() public {
        LoanId loanId = _openLoan(user, DEBT, 40);
        uint128 collateral = IUniPoolPair(address(pair)).getLoan(loanId).collateral;
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 aggregatorOut = 15_000e18;
        token0.mint(address(nordstern), aggregatorOut);

        Delegation memory delegation = _repayDelegation(loanId, DEBT, address(router), true);
        bytes memory swapData = abi.encodeCall(
            MockAggregator.mockSwap,
            (address(token1), uint256(collateral), address(token0), aggregatorOut, address(router))
        );

        bytes[] memory sub = new bytes[](2);
        sub[0] = abi.encode(
            address(pair), delegation, _sign(userKey, delegation), LoanBook.batchesFor(address(pair), delegation)
        );
        sub[1] = abi.encode(address(token1), address(token0), uint256(0), swapData);

        bytes[] memory outer = new bytes[](3);
        outer[0] = abi.encode(
            address(pair), address(token0), uint256(DEBT), abi.encodePacked(EXECUTE_FOR, NORDSTERN_SWAP), sub
        );
        outer[1] = _sweepInput(address(token0));
        outer[2] = _sweepInput(address(token1));

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), outer);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 0, "the loan is closed");
        assertGt(token0.balanceOf(user), userToken0Before, "the user keeps what the collateral bought");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        assertEq(token1.allowance(address(router), address(nordstern)), 0, "the nordstern approval was reset");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_flash_leverageCloseAfterInterestAccrues_revertsOnAPrincipalSizedFlash() public {
        LoanId loanId = _openLoan(user, DEBT, 40);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        Delegation memory delegation = _repayDelegation(loanId, DEBT, address(router), true);
        bytes[] memory batch = _closeBatch(loanId, delegation, DEBT);

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolRouter.RouterExecutionFailed.selector, 0, stdError.arithmeticError)
        );
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), batch);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the loan is still open");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(user, 0), 0, "the signature is still unused");
    }

    function test_flash_leverageCloseAfterInterestAccrues_succeedsOnAFlashSizedAtTheDebtWithInterest() public {
        LoanId loanId = _openLoan(user, DEBT, 40);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256 flashAmount = FixedPointMathLib.fullMulDivUp(
            IUniPoolPair(address(pair)).getLoan(loanId).scaledDebt,
            IUniPoolPair(address(pair)).previewInterestMultiplier0(vm.getBlockTimestamp() + 1 hours),
            RAY
        );
        assertGt(flashAmount, DEBT, "the debt grew past the principal");
        Delegation memory delegation = _repayDelegation(loanId, DEBT, address(router), true);
        bytes[] memory batch = _closeBatch(loanId, delegation, flashAmount);
        uint256 userToken0Before = token0.balanceOf(user);

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), batch);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 0, "the loan is closed");
        assertGt(token0.balanceOf(user), userToken0Before, "the user keeps the collateral's value net of the debt");
        assertEq(token0.balanceOf(address(router)), 0, "the flash surplus was swept back");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_flash_migrationMovesTheLoanToAnotherPair() public {
        LoanId loanId = _openLoan(user, DEBT, 40);
        uint128 collateral = IUniPoolPair(address(pair)).getLoan(loanId).collateral;
        bool borrowsToken0 = _isToken0Of(pairAC, address(token0));
        int24 liquidationTick = _liquidationTick(pairAC, borrowsToken0, 40);
        uint256 topUp = 5000e18;

        Delegation memory delegation = _repayDelegation(loanId, DEBT, address(router), false);

        bytes[] memory sub = new bytes[](3);
        sub[0] = abi.encode(
            address(pair), delegation, _sign(userKey, delegation), LoanBook.batchesFor(address(pair), delegation)
        );
        sub[1] = _swapInput(collateral, address(token1), address(tokenC));
        sub[2] = _borrowInput(address(pairAC), borrowsToken0, DEBT, liquidationTick);

        bytes[] memory outer = new bytes[](5);
        outer[0] = abi.encode(address(tokenC), ActionConstants.ADDRESS_THIS, uint160(topUp));
        outer[1] = abi.encode(
            address(pairAC), address(token0), uint256(DEBT), abi.encodePacked(EXECUTE_FOR, SWAP_IN, BORROW), sub
        );
        outer[2] = _sweepInput(address(token0));
        outer[3] = _sweepInput(address(token1));
        outer[4] = _sweepInput(address(tokenC));

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(PULL, FLASH, SWEEP, SWEEP, SWEEP), outer);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 0, "the old loan is gone");
        assertEq(OwnedLoans.countActive(pairAC, user), 1, "the user owns the new loan");
        LoanId migrated = OwnedLoans.ids(pairAC, user)[0];
        assertEq(pairAC.getLoan(migrated).amount, DEBT, "the debt moved over whole");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        assertEq(tokenC.balanceOf(address(router)), 0, "the router ends empty on tokenC");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
        _assertPairNotShort(pairAC, token0, borrowsToken0, "pairAC token0");
        _assertPairNotShort(pairAC, tokenC, !borrowsToken0, "pairAC tokenC");
    }

    function _openLoan(address asOwner, uint128 amount, int16 margin) internal returns (LoanId loanId_) {
        int24 liquidationTick = _liquidationTick(IUniPoolPair(address(pair)), true, margin);
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] =
            LoanParams({ amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true, loanParams: loanParams, owner: asOwner, to: asOwner, callbackData: ""
        });

        vm.startPrank(asOwner);
        token1.approve(address(pair), type(uint256).max);
        (LoanId[] memory ids,) = IUniPoolPair(address(pair)).borrowTracked(params);
        vm.stopPrank();
        loanId_ = ids[0];
    }

    function _liquidationTick(IUniPoolPair p, bool isToken0, int16 margin) internal returns (int24 tick_) {
        p.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        uint256 price = isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1;
        uint256 multiplier = isToken0 ? p.getInterestMultiplier0() : p.getInterestMultiplier1();
        tick_ = p.calcTickAtPrice(price, multiplier, p.previewYieldAccumulator(true), true) + p.getTickBuffer() + margin;
    }

    function _repayDelegation(LoanId loanId, uint128 amount, address to, bool requireCash)
        internal
        view
        returns (Delegation memory delegation_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: to,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: requireCash,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.Transfer, address(router))
                })
            )
        });
        delegation_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _sign(uint256 key, Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, IUniPoolPair(address(pair)).hashDelegation(vm.addr(key), delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _swapInput(uint128 amountIn, address tokenIn, address tokenOut)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(
            amountIn,
            uint128(0),
            _path(tokenIn, tokenOut),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
    }

    function _borrowInput(address target, bool isToken0, uint128 amount, int24 liquidationTick)
        internal
        pure
        returns (bytes memory input_)
    {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] =
            LoanParams({ amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: isToken0,
            loanParams: loanParams,
            owner: ActionConstants.MSG_SENDER,
            to: ActionConstants.ADDRESS_THIS,
            callbackData: ""
        });
        input_ = abi.encode(target, params, IUniPoolModule.PaymentType.Transfer);
    }

    function _closeBatch(LoanId loanId, Delegation memory delegation, uint256 flashAmount)
        internal
        view
        returns (bytes[] memory outer_)
    {
        bytes[] memory sub = new bytes[](2);
        sub[0] = abi.encode(
            address(pair), delegation, _sign(userKey, delegation), LoanBook.batchesFor(address(pair), delegation)
        );
        sub[1] = _swapInput(IUniPoolPair(address(pair)).getLoan(loanId).collateral, address(token1), address(token0));
        outer_ = new bytes[](3);
        outer_[0] = abi.encode(address(pair), address(token0), flashAmount, abi.encodePacked(EXECUTE_FOR, SWAP_IN), sub);
        outer_[1] = _sweepInput(address(token0));
        outer_[2] = _sweepInput(address(token1));
    }

    function _sweepInput(address token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }

    function _leverageOpenWithAggregator(MockAggregator aggregator, bytes memory swapCommand) internal {
        int24 liquidationTick = _liquidationTick(IUniPoolPair(address(pair)), true, 40);
        uint256 userToken1Before = token1.balanceOf(user);
        token1.mint(address(aggregator), AGGREGATOR_OUT);

        bytes memory swapData = abi.encodeCall(
            MockAggregator.mockSwap, (address(token0), uint256(DEBT), address(token1), AGGREGATOR_OUT, address(router))
        );

        bytes[] memory sub = new bytes[](2);
        sub[0] = abi.encode(address(token0), address(token1), uint256(0), swapData);
        sub[1] = _borrowInput(address(pair), true, DEBT, liquidationTick);

        bytes[] memory outer = new bytes[](4);
        outer[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(MARGIN));
        outer[1] = abi.encode(address(pair), address(token0), uint256(DEBT), abi.encodePacked(swapCommand, BORROW), sub);
        outer[2] = _sweepInput(address(token0));
        outer[3] = _sweepInput(address(token1));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(user, address(pair), address(token0), DEBT);
        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(
            user, address(token0), address(token1), address(aggregator), DEBT, AGGREGATOR_OUT
        );
        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(PULL, FLASH, SWEEP, SWEEP), outer);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the user owns the leveraged loan");
        LoanId loanId = OwnedLoans.ids(IUniPoolPair(address(pair)), user)[0];
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).amount, DEBT, "the loan is the borrowed size");
        assertLt(userToken1Before - token1.balanceOf(user), MARGIN, "only part of the margin was consumed");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        assertEq(token0.allowance(address(router), address(aggregator)), 0, "the aggregator approval was reset");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function _borrowFirstBatch(
        bytes memory swapCommand,
        bytes memory swapInput,
        uint256 pull,
        uint256 topUpMax,
        int24 liquidationTick
    ) internal view returns (bytes memory commands_, bytes[] memory outer_) {
        bytes[] memory sub = new bytes[](3);
        sub[0] = _borrowInput(address(pair), true, DEBT, liquidationTick);
        sub[1] = swapInput;
        sub[2] = abi.encode(address(token1), COLLATERAL_FLASH, uint160(topUpMax));

        outer_ = new bytes[](4);
        outer_[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(pull));
        outer_[1] = abi.encode(
            address(pair), address(token1), COLLATERAL_FLASH, abi.encodePacked(BORROW, swapCommand, TOP_UP), sub
        );
        outer_[2] = _sweepInput(address(token0));
        outer_[3] = _sweepInput(address(token1));
        commands_ = abi.encodePacked(PULL, FLASH, SWEEP, SWEEP);
    }

    function _openBorrowFirst(
        bytes memory swapCommand,
        bytes memory swapInput,
        uint256 pull,
        uint256 topUpMax,
        int24 liquidationTick
    ) internal returns (uint256 margin_, uint256 pairDelta_) {
        uint256 userBefore = token1.balanceOf(user);
        uint256 pairBefore = token1.balanceOf(address(pair));
        uint256 loansBefore = OwnedLoans.countActive(IUniPoolPair(address(pair)), user);
        (bytes memory commands, bytes[] memory outer) =
            _borrowFirstBatch(swapCommand, swapInput, pull, topUpMax, liquidationTick);

        vm.prank(user);
        LoanBook.routerExecute(router, commands, outer);

        margin_ = userBefore - token1.balanceOf(user);
        pairDelta_ = token1.balanceOf(address(pair)) - pairBefore;
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), loansBefore + 1, "the user owns the loan");
        LoanId loanId = OwnedLoans.ids(IUniPoolPair(address(pair)), user)[loansBefore];
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).amount, DEBT, "the loan is the borrowed size");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function _openBorrowFirstWithAggregator(MockAggregator aggregator, bytes memory swapCommand) internal {
        int24 liquidationTick = _liquidationTick(IUniPoolPair(address(pair)), true, 40);
        token1.mint(address(aggregator), AGGREGATOR_OUT);
        bytes memory swapData = abi.encodeCall(
            MockAggregator.mockSwap, (address(token0), uint256(DEBT), address(token1), AGGREGATOR_OUT, address(router))
        );

        (uint256 margin, uint256 pairDelta) = _openBorrowFirst(
            swapCommand, abi.encode(address(token0), address(token1), uint256(0), swapData), 0, MARGIN, liquidationTick
        );

        assertEq(margin, pairDelta - AGGREGATOR_OUT, "the wallet paid the pair's take less the route's output");
        assertEq(token0.allowance(address(router), address(aggregator)), 0, "the aggregator approval was reset");
    }
}
