// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { SafeTransferLib } from "solady-0.1/utils/SafeTransferLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { MockAggregator } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UniPoolRouterCommandsTest is UniPoolRouterFixture {
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;

    address internal constant ADDRESS_THIS = ActionConstants.ADDRESS_THIS;

    address internal recipient = address(0xBEEF);

    function test_removeLiquidity_burnsTheLpsTokensAndPaysTheInitiator() public {
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        uint256 burned = lpBalance / 10;
        uint256 token0Before = token0.balanceOf(lp);
        uint256 token1Before = token1.balanceOf(lp);
        vm.startPrank(lp);
        lpOf(address(pair)).approve(address(router), burned);
        vm.stopPrank();

        IUniPoolModule.RemoveLiquidityParams memory params = IUniPoolModule.RemoveLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            liquidity: burned,
            amountAMin: 0,
            amountBMin: 0,
            to: MSG_SENDER
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);

        vm.prank(lp);
        router.execute(_cmd(Commands.UNIPOOL_REMOVE_LIQUIDITY), inputs);

        assertEq(lpOf(address(pair)).balanceOf(lp), lpBalance - burned, "the LP tokens were burned");
        assertGt(token0.balanceOf(lp), token0Before, "token0 came back to the initiator");
        assertGt(token1.balanceOf(lp), token1Before, "token1 came back to the initiator");
        assertEq(token0.balanceOf(address(router)), 0, "nothing stays on the router");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        assertEq(lpOf(address(pair)).balanceOf(address(router)), 0, "no LP stays on the router");
    }

    function test_removeLiquidity_permit2PullsTheLpsTokensIntoTheRouterAndBurnsThem() public {
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        uint256 burned = lpBalance / 10;
        uint256 supplyBefore = lpOf(address(pair)).totalSupply();
        vm.startPrank(lp);
        lpOf(address(pair)).approve(address(permit2), burned);
        vm.stopPrank();

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(_removeParams(burned), IUniPoolModule.PaymentType.Permit2);

        vm.prank(lp);
        router.execute(_cmd(Commands.UNIPOOL_REMOVE_LIQUIDITY), inputs);

        assertEq(lpOf(address(pair)).balanceOf(lp), lpBalance - burned, "the LP tokens were burned");
        assertEq(lpOf(address(pair)).totalSupply(), supplyBefore - burned, "the supply shrank by the burned amount");
        assertEq(lpOf(address(pair)).balanceOf(address(router)), 0, "no LP stays on the router");
    }

    function test_removeLiquidity_transferBurnsLpTheRouterAlreadyHolds() public {
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        uint256 burned = lpBalance / 10;
        uint256 supplyBefore = lpOf(address(pair)).totalSupply();
        vm.startPrank(lp);
        lpOf(address(pair)).approve(address(permit2), burned);
        vm.stopPrank();

        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(address(lpOf(address(pair))), ADDRESS_THIS, uint160(burned));
        inputs[1] = abi.encode(_removeParams(burned), IUniPoolModule.PaymentType.Transfer);

        vm.prank(lp);
        router.execute(
            abi.encodePacked(_cmd(Commands.PERMIT2_TRANSFER_FROM), _cmd(Commands.UNIPOOL_REMOVE_LIQUIDITY)), inputs
        );

        assertEq(lpOf(address(pair)).balanceOf(lp), lpBalance - burned, "the LP tokens were burned");
        assertEq(lpOf(address(pair)).totalSupply(), supplyBefore - burned, "the supply shrank by the burned amount");
        assertEq(lpOf(address(pair)).balanceOf(address(router)), 0, "no LP stays on the router");
    }

    function test_liquidate_runsOnAPair_andAFakePairIsTolerableOnlyWhenFlagged() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair));
        router.execute(_cmd(Commands.UNIPOOL_LIQUIDATE), inputs);

        inputs[0] = abi.encode(address(0xBAD));
        vm.expectRevert();
        router.execute(_cmd(Commands.UNIPOOL_LIQUIDATE), inputs);

        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LIQUIDATE)) | Commands.FLAG_ALLOW_REVERT), inputs);
    }

    function test_permit2Permit_isForwardedForTheInitiator() public {
        IAllowanceTransfer.PermitSingle memory permitSingle = IAllowanceTransfer.PermitSingle({
            details: IAllowanceTransfer.PermitDetails({
                token: address(token0), amount: 1000, expiration: uint48(vm.getBlockTimestamp() + 1 days), nonce: 3
            }),
            spender: address(router),
            sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(permitSingle, bytes(hex"c0ffee"));

        vm.prank(trader);
        router.execute(_cmd(Commands.PERMIT2_PERMIT), inputs);

        (
            address token,
            uint160 amount,
            uint48 expiration,
            uint48 nonce,
            address spender,
            uint256 sigDeadline,
            bytes memory signature
        ) = permit2.lastPermit(trader);
        assertEq(token, address(token0), "token");
        assertEq(amount, 1000, "amount");
        assertEq(expiration, uint48(vm.getBlockTimestamp() + 1 days), "expiration");
        assertEq(nonce, 3, "nonce");
        assertEq(spender, address(router), "spender");
        assertEq(sigDeadline, vm.getBlockTimestamp() + 1 hours, "deadline");
        assertEq(signature, hex"c0ffee", "signature");
    }

    function test_permit2TransferFrom_pullsFromTheInitiator_thenSweepReturnsIt() public {
        token0.mint(trader, 5e18);
        vm.prank(trader);
        token0.approve(address(permit2), type(uint256).max);

        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(address(token0), ADDRESS_THIS, uint160(5e18));
        inputs[1] = abi.encode(address(token0), MSG_SENDER, uint256(0), uint256(0));

        vm.prank(trader);
        router.execute(abi.encodePacked(_cmd(Commands.PERMIT2_TRANSFER_FROM), _cmd(Commands.SWEEP)), inputs);

        assertEq(token0.balanceOf(trader), 5e18, "pulled onto the router, then swept back to the initiator");
        assertEq(token0.balanceOf(address(router)), 0, "the router is empty");
    }

    function test_permit2TransferFrom_zeroRecipient_revertsZeroAddress() public {
        token0.mint(trader, 5e18);
        vm.prank(trader);
        token0.approve(address(permit2), type(uint256).max);
        uint256 traderBefore = token0.balanceOf(trader);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), address(0), uint160(5e18));

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.execute(_cmd(Commands.PERMIT2_TRANSFER_FROM), inputs);

        assertEq(token0.balanceOf(trader), traderBefore, "nothing was pulled");
    }

    function test_permit2TopUp_pullsOnlyWhatTheRouterLacks_fromTheInitiator() public {
        token0.mint(trader, 5e18);
        token0.mint(address(router), 3e18);
        vm.prank(trader);
        token0.approve(address(permit2), type(uint256).max);

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), uint256(5e18), uint160(5e18));

        vm.prank(trader);
        router.execute(_cmd(Commands.PERMIT2_TOP_UP), inputs);

        assertEq(token0.balanceOf(address(router)), 5e18, "the router holds the target");
        assertEq(token0.balanceOf(trader), 3e18, "only the shortfall left the initiator");
    }

    function test_permit2TopUp_routerAtOrAboveTheTarget_pullsNothing() public {
        token0.mint(trader, 5e18);
        token0.mint(address(router), 7e18);
        vm.prank(trader);
        token0.approve(address(permit2), type(uint256).max);

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), uint256(5e18), uint160(0));

        vm.prank(trader);
        router.execute(_cmd(Commands.PERMIT2_TOP_UP), inputs);

        assertEq(token0.balanceOf(address(router)), 7e18, "the router keeps what it holds");
        assertEq(token0.balanceOf(trader), 5e18, "nothing was pulled");
    }

    function test_permit2TopUp_shortfallAboveTheBound_reverts() public {
        token0.mint(trader, 5e18);
        token0.mint(address(router), 3e18);
        vm.prank(trader);
        token0.approve(address(permit2), type(uint256).max);

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), uint256(5e18), uint160(1e18));

        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterTopUpExceedsMax.selector, 2e18, 1e18));
        router.execute(_cmd(Commands.PERMIT2_TOP_UP), inputs);

        assertEq(token0.balanceOf(trader), 5e18, "nothing was pulled");
    }

    function testFuzz_permit2TopUp_pullsExactlyTheShortfallWithinTheBound(
        uint128 held,
        uint128 target,
        uint128 maxAmount
    ) public {
        token0.mint(address(router), held);
        token0.mint(trader, type(uint128).max);
        vm.prank(trader);
        token0.approve(address(permit2), type(uint256).max);
        uint256 shortfall = target > held ? target - held : 0;

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), uint256(target), uint160(maxAmount));

        vm.prank(trader);
        if (shortfall > maxAmount) {
            vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterTopUpExceedsMax.selector, shortfall, maxAmount));
            router.execute(_cmd(Commands.PERMIT2_TOP_UP), inputs);
            return;
        }
        router.execute(_cmd(Commands.PERMIT2_TOP_UP), inputs);

        assertEq(
            token0.balanceOf(address(router)),
            uint256(held) + shortfall,
            "the router holds the larger of held and target"
        );
        assertEq(token0.balanceOf(trader), type(uint128).max - shortfall, "exactly the shortfall left the initiator");
    }

    function test_wrapEth_wrapsTheSentValue_forTheInitiator() public {
        vm.deal(trader, 2 ether);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(MSG_SENDER, uint256(2 ether));

        vm.prank(trader);
        router.execute{ value: 2 ether }(_cmd(Commands.WRAP_ETH), inputs);

        assertEq(weth.balanceOf(trader), 2 ether, "the initiator holds the WETH");
        assertEq(address(router).balance, 0, "no ETH left on the router");
    }

    function test_wrapEth_contractBalanceSentinel_andInsufficientEth() public {
        vm.deal(trader, 1 ether);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(MSG_SENDER, ActionConstants.CONTRACT_BALANCE);

        vm.prank(trader);
        router.execute{ value: 1 ether }(_cmd(Commands.WRAP_ETH), inputs);
        assertEq(weth.balanceOf(trader), 1 ether, "the sentinel wraps the whole balance");

        inputs[0] = abi.encode(MSG_SENDER, uint256(1));
        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterInsufficientETH.selector);
        router.execute(_cmd(Commands.WRAP_ETH), inputs);
    }

    function test_unwrapEth_paysTheInitiator_andEnforcesTheMinimum() public {
        vm.deal(address(this), 3 ether);
        weth.deposit{ value: 3 ether }();
        weth.transfer(address(router), 3 ether);
        bytes[] memory inputs = new bytes[](1);

        inputs[0] = abi.encode(MSG_SENDER, uint256(4 ether));
        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterInsufficientETH.selector);
        router.execute(_cmd(Commands.UNWRAP_ETH), inputs);

        inputs[0] = abi.encode(MSG_SENDER, uint256(3 ether));
        vm.prank(trader);
        router.execute(_cmd(Commands.UNWRAP_ETH), inputs);

        assertEq(trader.balance, 3 ether, "the initiator received the ETH");
        assertEq(weth.balanceOf(address(router)), 0, "no WETH left on the router");
    }

    function test_wrapEth_zeroRecipient_revertsZeroAddress() public {
        vm.deal(trader, 1 ether);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(0), uint256(1 ether));

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.execute{ value: 1 ether }(_cmd(Commands.WRAP_ETH), inputs);

        assertEq(trader.balance, 1 ether, "the ETH stayed with the initiator");
    }

    function test_unwrapEth_zeroRecipient_revertsZeroAddress() public {
        vm.deal(address(this), 3 ether);
        weth.deposit{ value: 3 ether }();
        weth.transfer(address(router), 3 ether);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(0), uint256(0));

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.execute(_cmd(Commands.UNWRAP_ETH), inputs);

        assertEq(weth.balanceOf(address(router)), 3 ether, "the WETH stayed on the router");
    }

    function test_unwrapEth_zeroRecipient_revertsEvenWithNothingToUnwrap() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(0), uint256(0));

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.execute(_cmd(Commands.UNWRAP_ETH), inputs);
    }

    function test_ensoSwap_tradesTheRoutersBalanceOnTheWiredVenue() public {
        token0.mint(address(router), 10e18);
        token1.mint(address(enso), 4e18);
        bytes memory ensoCalldata =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, address(router)));
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(address(token0), address(token1), uint256(0), ensoCalldata);
        inputs[1] = abi.encode(address(token1), MSG_SENDER, uint256(0), uint256(0));

        vm.prank(trader);
        router.execute(abi.encodePacked(_cmd(Commands.ENSO_SWAP), _cmd(Commands.SWEEP)), inputs);

        assertEq(token0.balanceOf(address(router)), 0, "the input left the router");
        assertEq(token1.balanceOf(trader), 4e18, "the output was swept to the initiator");
        assertEq(token0.allowance(address(router), address(enso)), 0, "the approval was reset");
    }

    function test_swapExactIn_stillPaysTheNamedRecipient() public {
        token0.mint(trader, 1e18);
        vm.prank(trader);
        token0.approve(address(router), 1e18);
        address[] memory path = _path(address(token0), address(token1));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(uint128(1e18), uint128(0), path, borrower, IUniPoolModule.PaymentType.TransferFrom);

        vm.prank(trader);
        router.execute(_cmd(Commands.UNIPOOL_SWAP_EXACT_IN), inputs);

        assertGt(token1.balanceOf(borrower), 0, "a swap's own recipient may be a third party");
    }

    function test_sweep_paysANamedThirdParty() public {
        token0.mint(address(router), 10e18);
        uint256 borrowerBefore = token0.balanceOf(borrower);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), borrower, uint256(0), uint256(0));

        vm.prank(trader);
        router.execute(_cmd(Commands.SWEEP), inputs);

        assertEq(token0.balanceOf(borrower) - borrowerBefore, 10e18, "the whole balance went to the third party");
        assertEq(token0.balanceOf(address(router)), 0, "the router is empty");
    }

    function test_unwrapEth_keptOnTheRouter_thenSweepEth_paysTheNamedRecipient() public {
        vm.deal(address(this), 3 ether);
        weth.deposit{ value: 3 ether }();
        weth.transfer(address(router), 3 ether);
        uint256 borrowerBefore = borrower.balance;
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(ADDRESS_THIS, uint256(3 ether));
        inputs[1] = abi.encode(SweepModule.ETH, borrower, uint256(3 ether), uint256(0));

        vm.prank(trader);
        router.execute(abi.encodePacked(_cmd(Commands.UNWRAP_ETH), _cmd(Commands.SWEEP)), inputs);

        assertEq(borrower.balance - borrowerBefore, 3 ether, "the unwrapped ETH was swept to the third party");
        assertEq(address(router).balance, 0, "no ETH left on the router");
        assertEq(weth.balanceOf(address(router)), 0, "no WETH left on the router");
    }

    function test_transfer_paysAnAmountOfTheRoutersToken_toAnyRecipient() public {
        token0.mint(address(router), 10e18);
        uint256 borrowerBefore = token0.balanceOf(borrower);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), borrower, uint256(4e18));

        vm.prank(trader);
        router.execute(_cmd(Commands.TRANSFER), inputs);

        assertEq(token0.balanceOf(borrower) - borrowerBefore, 4e18, "the third party was paid the amount");
        assertEq(token0.balanceOf(address(router)), 6e18, "the rest stays on the router");
    }

    function test_transfer_contractBalanceSentinel_paysTheWholeBalance_toTheInitiator() public {
        token0.mint(address(router), 10e18);
        uint256 traderBefore = token0.balanceOf(trader);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), MSG_SENDER, ActionConstants.CONTRACT_BALANCE);

        vm.prank(trader);
        router.execute(_cmd(Commands.TRANSFER), inputs);

        assertEq(token0.balanceOf(trader) - traderBefore, 10e18, "the sentinel pays the whole balance");
        assertEq(token0.balanceOf(address(router)), 0, "the router is empty");
    }

    function test_transfer_eth_paysAnAmountOfTheRoutersEth_toAnyRecipient() public {
        vm.deal(address(router), 3 ether);
        uint256 borrowerBefore = borrower.balance;
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(SweepModule.ETH, borrower, uint256(1 ether));

        vm.prank(trader);
        router.execute(_cmd(Commands.TRANSFER), inputs);

        assertEq(borrower.balance - borrowerBefore, 1 ether, "the third party was paid the ETH");
        assertEq(address(router).balance, 2 ether, "the rest stays on the router");
    }

    function test_transfer_moreThanTheRoutersBalance_reverts() public {
        token0.mint(address(router), 1e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), borrower, uint256(2e18));

        vm.prank(trader);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        router.execute(_cmd(Commands.TRANSFER), inputs);

        assertEq(token0.balanceOf(address(router)), 1e18, "nothing left the router");
    }

    function test_transfer_zeroRecipient_revertsZeroAddress() public {
        token0.mint(address(router), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), address(0), uint256(10e18));

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.execute(_cmd(Commands.TRANSFER), inputs);

        assertEq(token0.balanceOf(address(router)), 10e18, "nothing left the router");
    }

    function test_transfer_eth_zeroRecipient_revertsZeroAddress() public {
        vm.deal(address(router), 1 ether);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(SweepModule.ETH, address(0), uint256(1 ether));

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.execute(_cmd(Commands.TRANSFER), inputs);

        assertEq(address(router).balance, 1 ether, "the ETH stayed on the router");
    }

    function test_permit2PermitBatch_isForwardedForTheInitiator() public {
        IAllowanceTransfer.PermitDetails[] memory details = new IAllowanceTransfer.PermitDetails[](2);
        details[0] = IAllowanceTransfer.PermitDetails({
            token: address(token0), amount: 1000, expiration: uint48(vm.getBlockTimestamp() + 1 days), nonce: 3
        });
        details[1] = IAllowanceTransfer.PermitDetails({
            token: address(token1), amount: 2000, expiration: uint48(vm.getBlockTimestamp() + 2 days), nonce: 4
        });
        IAllowanceTransfer.PermitBatch memory permitBatch = IAllowanceTransfer.PermitBatch({
            details: details, spender: address(router), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(permitBatch, bytes(hex"c0ffee"));

        vm.prank(trader);
        router.execute(_cmd(Commands.PERMIT2_PERMIT_BATCH), inputs);

        (IAllowanceTransfer.PermitBatch memory forwarded, bytes memory signature) =
            abi.decode(permit2.lastPermitBatch(trader), (IAllowanceTransfer.PermitBatch, bytes));
        assertEq(forwarded.details.length, 2, "both permits");
        assertEq(forwarded.details[0].token, address(token0), "token 0");
        assertEq(forwarded.details[0].amount, 1000, "amount 0");
        assertEq(forwarded.details[0].expiration, uint48(vm.getBlockTimestamp() + 1 days), "expiration 0");
        assertEq(forwarded.details[0].nonce, 3, "nonce 0");
        assertEq(forwarded.details[1].token, address(token1), "token 1");
        assertEq(forwarded.details[1].amount, 2000, "amount 1");
        assertEq(forwarded.details[1].expiration, uint48(vm.getBlockTimestamp() + 2 days), "expiration 1");
        assertEq(forwarded.details[1].nonce, 4, "nonce 1");
        assertEq(forwarded.spender, address(router), "spender");
        assertEq(forwarded.sigDeadline, vm.getBlockTimestamp() + 1 hours, "deadline");
        assertEq(signature, hex"c0ffee", "signature");
        assertEq(permit2.lastPermitBatch(address(router)).length, 0, "the owner is the initiator, not the router");
    }

    function test_permit2TransferFromBatch_pullsFromTheInitiator_toEachNamedRecipient() public {
        token0.mint(trader, 5e18);
        token1.mint(trader, 7e18);
        vm.startPrank(trader);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        uint256 traderToken0Before = token0.balanceOf(trader);
        uint256 traderToken1Before = token1.balanceOf(trader);
        uint256 routerToken0Before = token0.balanceOf(address(router));
        uint256 borrowerToken1Before = token1.balanceOf(borrower);

        IAllowanceTransfer.AllowanceTransferDetails[] memory batch =
            new IAllowanceTransfer.AllowanceTransferDetails[](2);
        batch[0] = IAllowanceTransfer.AllowanceTransferDetails({
            from: trader, to: address(router), amount: 5e18, token: address(token0)
        });
        batch[1] = IAllowanceTransfer.AllowanceTransferDetails({
            from: trader, to: borrower, amount: 7e18, token: address(token1)
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(batch);

        vm.prank(trader);
        router.execute(_cmd(Commands.PERMIT2_TRANSFER_FROM_BATCH), inputs);

        assertEq(traderToken0Before - token0.balanceOf(trader), 5e18, "token0 left the initiator");
        assertEq(token0.balanceOf(address(router)) - routerToken0Before, 5e18, "token0 landed on the router");
        assertEq(traderToken1Before - token1.balanceOf(trader), 7e18, "token1 left the initiator");
        assertEq(token1.balanceOf(borrower) - borrowerToken1Before, 7e18, "token1 landed on the named recipient");
    }

    function test_permit2TransferFromBatch_rejectsAnEntryPullingFromSomeoneElse() public {
        token0.mint(borrower, 5e18);
        vm.prank(borrower);
        token0.approve(address(permit2), type(uint256).max);
        uint256 borrowerBefore = token0.balanceOf(borrower);

        IAllowanceTransfer.AllowanceTransferDetails[] memory batch =
            new IAllowanceTransfer.AllowanceTransferDetails[](1);
        batch[0] = IAllowanceTransfer.AllowanceTransferDetails({
            from: borrower, to: trader, amount: 5e18, token: address(token0)
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(batch);

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterInvalidPermit2From.selector);
        router.execute(_cmd(Commands.PERMIT2_TRANSFER_FROM_BATCH), inputs);

        assertEq(token0.balanceOf(borrower), borrowerBefore, "nothing was pulled");
    }

    function test_permit2TransferFromBatch_anEntryPayingZero_revertsZeroAddress() public {
        token0.mint(trader, 5e18);
        token1.mint(trader, 7e18);
        vm.startPrank(trader);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        uint256 traderToken0Before = token0.balanceOf(trader);
        uint256 traderToken1Before = token1.balanceOf(trader);

        IAllowanceTransfer.AllowanceTransferDetails[] memory batch =
            new IAllowanceTransfer.AllowanceTransferDetails[](2);
        batch[0] = IAllowanceTransfer.AllowanceTransferDetails({
            from: trader, to: address(router), amount: 5e18, token: address(token0)
        });
        batch[1] = IAllowanceTransfer.AllowanceTransferDetails({
            from: trader, to: address(0), amount: 7e18, token: address(token1)
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(batch);

        vm.prank(trader);
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.execute(_cmd(Commands.PERMIT2_TRANSFER_FROM_BATCH), inputs);

        assertEq(token0.balanceOf(trader), traderToken0Before, "no entry was pulled");
        assertEq(token1.balanceOf(trader), traderToken1Before, "no entry was pulled");
    }

    function _cmd(uint256 command) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(uint8(command)));
    }

    function _removeParams(uint256 liquidity) internal view returns (IUniPoolModule.RemoveLiquidityParams memory) {
        return IUniPoolModule.RemoveLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            liquidity: liquidity,
            amountAMin: 0,
            amountBMin: 0,
            to: MSG_SENDER
        });
    }

    function _sweepInput(address token, address to, uint256 amountOutMin, uint256 amountOutThreshold)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(token, to, amountOutMin, amountOutThreshold);
    }

    function test_execute_flaggedFailingSweepDoesNotAbortFollowingCommand() public {
        token0.mint(address(router), 1000e18);

        bytes1 sweep = bytes1(uint8(Commands.SWEEP));
        bytes memory commands = abi.encodePacked(sweep | Commands.FLAG_ALLOW_REVERT, sweep);

        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _sweepInput(address(tokenC), recipient, 1, 1);
        inputs[1] = _sweepInput(address(token0), recipient, 1, 1);

        router.execute(commands, inputs);

        assertEq(token0.balanceOf(recipient), 1000e18);
        assertEq(token0.balanceOf(address(router)), 0);
    }

    function test_execute_flaggedFailingSweepAloneDoesNotRevert() public {
        bytes memory commands = abi.encodePacked(bytes1(uint8(Commands.SWEEP)) | Commands.FLAG_ALLOW_REVERT);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _sweepInput(address(tokenC), recipient, 1, 1);

        router.execute(commands, inputs);

        assertEq(tokenC.balanceOf(recipient), 0);
    }

    function test_execute_unflaggedFailingSweepAbortsBatch() public {
        token0.mint(address(router), 1000e18);

        bytes1 sweep = bytes1(uint8(Commands.SWEEP));
        bytes memory commands = abi.encodePacked(sweep, sweep);

        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _sweepInput(address(tokenC), recipient, 1, 1);
        inputs[1] = _sweepInput(address(token0), recipient, 1, 1);

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        router.execute(commands, inputs);

        assertEq(token0.balanceOf(recipient), 0);
    }

    function test_execute_undefinedOpcodeAlwaysRevertsEvenWhenFlagged() public {
        bytes1 undefinedOpcode = bytes1(uint8(0x29));
        bytes memory commands = abi.encodePacked(undefinedOpcode | Commands.FLAG_ALLOW_REVERT);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = "";

        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, uint256(0x29)));
        router.execute(commands, inputs);
    }
}
