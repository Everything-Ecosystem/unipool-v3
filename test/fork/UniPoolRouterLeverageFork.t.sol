// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { UniPoolRouterForkFixture } from "./UniPoolRouterForkFixture.sol";
import { ForkRoutes } from "./fixtures/ForkRoutes.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPair;

contract UniPoolRouterLeverageForkTest is UniPoolRouterForkFixture {
    struct Balances {
        uint256 traderWeth;
        uint256 traderUsdc;
        uint256 pairWeth;
        uint256 pairUsdc;
        uint256 morphoUsdc;
        uint256 protocolFeeWeth;
    }

    function test_flash_leverageOpenFromMorphoThroughEnso() public {
        _leverageOpen(MORPHO, ENSO_SWAP, ForkRoutes.ENSO_OPEN, ForkRoutes.ENSO_OPEN_MIN_OUT);
    }

    function test_flash_leverageOpenFromMorphoThroughNordstern() public {
        _leverageOpen(MORPHO, NORDSTERN_SWAP, ForkRoutes.NORDSTERN_OPEN, ForkRoutes.NORDSTERN_OPEN_MIN_OUT);
    }

    function test_flash_leverageOpenFromThePairThroughEnso() public {
        _leverageOpen(address(pair), ENSO_SWAP, ForkRoutes.ENSO_OPEN, ForkRoutes.ENSO_OPEN_MIN_OUT);
    }

    function test_flash_leverageCloseFromMorphoThroughEnso() public {
        LoanId loanId = _openLoanOnThePair();
        LoanInfo memory loan = pair.getLoan(loanId);
        assertGe(loan.collateral, ForkRoutes.CLOSE_AMOUNT_IN, "the close sells part of the collateral only");
        Balances memory before = _balances();

        Delegation memory delegation = _repayDelegation(loanId, loan.amount);
        bytes[] memory sub = new bytes[](2);
        sub[0] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
        sub[1] = _aggregatorInput(WETH, USDC, ForkRoutes.ENSO_CLOSE);

        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _flashInput(MORPHO, loan.amount, abi.encodePacked(EXECUTE_FOR, ENSO_SWAP), sub);
        inputs[1] = _sweepInput(USDC);
        inputs[2] = _sweepInput(WETH);

        vm.prank(trader, trader);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), inputs);

        Balances memory afterClose = _balances();
        assertEq(OwnedLoans.countActive(pair, trader), 0, "the loan is closed");
        assertEq(
            afterClose.traderWeth - before.traderWeth,
            loan.collateral - ForkRoutes.CLOSE_AMOUNT_IN,
            "the trader gets back the collateral the close did not sell"
        );
        assertGe(
            afterClose.traderUsdc - before.traderUsdc,
            ForkRoutes.ENSO_CLOSE_MIN_OUT - loan.amount,
            "the trader keeps what the sold collateral bought beyond the debt"
        );
        assertEq(before.pairWeth - afterClose.pairWeth, loan.collateral, "the pair releases the whole collateral");
        assertEq(afterClose.pairUsdc - before.pairUsdc, loan.amount, "the pair is repaid the debt");
        assertEq(afterClose.morphoUsdc, before.morphoUsdc, "morpho is repaid whole");
        _assertRouterEmpty();
        _assertPairNotShort();
    }

    function _leverageOpen(address flashSource, bytes memory swapCommand, bytes memory route, uint256 routeMinOut)
        internal
    {
        uint128 margin = uint128(ForkRoutes.ENSO_OPEN_MIN_OUT * 4 / 5);
        deal(WETH, trader, margin);
        int24 liquidationTick = _liquidationTick();
        Balances memory before = _balances();

        bytes[] memory sub = new bytes[](2);
        sub[0] = _aggregatorInput(USDC, WETH, route);
        sub[1] = _borrowInput(ForkRoutes.DEBT, liquidationTick);

        bytes[] memory inputs = new bytes[](5);
        inputs[0] = _permitInput(WETH, margin);
        inputs[1] = _pullInput(WETH, margin);
        inputs[2] = _flashInput(flashSource, ForkRoutes.DEBT, abi.encodePacked(swapCommand, BORROW), sub);
        inputs[3] = _sweepInput(WETH);
        inputs[4] = _sweepInput(USDC);

        vm.prank(trader, trader);
        LoanBook.routerExecute(router, abi.encodePacked(PERMIT, PULL, FLASH, SWEEP, SWEEP), inputs);

        Balances memory afterOpen = _balances();
        assertEq(OwnedLoans.countActive(pair, trader), 1, "the trader owns the leveraged loan");
        LoanInfo memory loan = pair.getLoan(OwnedLoans.ids(pair, trader)[0]);
        assertFalse(loan.isToken0, "the loan borrows USDC");
        assertEq(loan.tick, liquidationTick, "the loan sits on the tick the batch named");
        assertEq(loan.amount, ForkRoutes.DEBT, "the debt is the flashed amount");
        assertGt(loan.collateral, margin, "the collateral exceeds the trader's own margin");

        uint256 wethIntoPair = afterOpen.pairWeth - before.pairWeth;
        uint256 wethBackToTrader = afterOpen.traderWeth + margin - before.traderWeth;
        assertEq(
            wethIntoPair,
            uint256(loan.collateral) + afterOpen.protocolFeeWeth - before.protocolFeeWeth,
            "the pair took the collateral and the loan fee"
        );
        assertGt(wethBackToTrader, 0, "the trader gets the unused WETH back");
        assertGe(
            wethIntoPair + wethBackToTrader,
            margin + routeMinOut,
            "the route delivered at least its minimum to the batch"
        );
        assertEq(afterOpen.traderUsdc, before.traderUsdc, "the trader's USDC is untouched");
        assertEq(before.pairUsdc - afterOpen.pairUsdc, ForkRoutes.DEBT, "the pair lent exactly the debt");
        assertEq(afterOpen.morphoUsdc, before.morphoUsdc, "morpho is repaid whole");
        _assertRouterEmpty();
        _assertPairNotShort();
    }

    function _openLoanOnThePair() internal returns (LoanId loanId_) {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({
            amountOut: ForkRoutes.DEBT, liquidationTick: _liquidationTick(), maxCollateralIn: type(uint128).max
        });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: false, loanParams: loanParams, owner: trader, to: trader, callbackData: ""
        });

        deal(WETH, trader, 10 ether);
        vm.startPrank(trader, trader);
        IERC20(WETH).approve(address(pair), type(uint256).max);
        (LoanId[] memory ids,) = pair.borrowTracked(params);
        IERC20(WETH).approve(address(pair), 0);
        vm.stopPrank();
        loanId_ = ids[0];
    }

    function _repayDelegation(LoanId loanId, uint128 amount) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: address(router),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: true,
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

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderKey, pair.hashDelegation(trader, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _balances() internal view returns (Balances memory balances_) {
        (uint256 protocolFeeWeth,) = pair.getAccumulatedProtocolFees();
        balances_ = Balances({
            traderWeth: IERC20(WETH).balanceOf(trader),
            traderUsdc: IERC20(USDC).balanceOf(trader),
            pairWeth: IERC20(WETH).balanceOf(address(pair)),
            pairUsdc: IERC20(USDC).balanceOf(address(pair)),
            morphoUsdc: IERC20(USDC).balanceOf(MORPHO),
            protocolFeeWeth: protocolFeeWeth
        });
    }
}
