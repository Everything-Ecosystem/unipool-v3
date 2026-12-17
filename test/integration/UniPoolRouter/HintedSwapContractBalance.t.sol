// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract HintedSwapContractBalanceTest is UniPoolRouterFixture {
    bytes1 internal constant SWAP_IN = bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN));
    bytes1 internal constant SWAP_IN_HINTED = bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED));
    bytes1 internal constant SWAP_OUT_HINTED = bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED));
    bytes1 internal constant PULL = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM));

    uint256 internal constant CONTRACT_BALANCE = ActionConstants.CONTRACT_BALANCE;
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    uint128 internal constant FUNDED = 12_345_678_901_234_567_890_123;
    uint256 internal constant HINTS = 1;
    uint128 internal constant EXACT_OUT = 1e18;

    address internal user = makeAddr("user");
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        token0.mint(user, 10_000_000e18);
        vm.startPrank(user);
        token0.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_swapExactInHinted_contractBalance_spendsTheWholeRouterBalance() public {
        uint256 snapshot = vm.snapshotState();
        uint256 literalOut = _fundedSwapInDelivered(SWAP_IN_HINTED, _hinted(_swapInInput(FUNDED, _transfer())));
        vm.revertToState(snapshot);
        uint256 plainOut = _fundedSwapInDelivered(SWAP_IN, _swapInInput(CONTRACT_BALANCE, _transfer()));
        vm.revertToState(snapshot);

        uint256 sentinelOut =
            _fundedSwapInDelivered(SWAP_IN_HINTED, _hinted(_swapInInput(CONTRACT_BALANCE, _transfer())));

        assertGt(sentinelOut, 0, "the hinted swap delivered");
        assertEq(sentinelOut, literalOut, "the sentinel swaps exactly the Router's balance");
        assertEq(sentinelOut, plainOut, "the hinted twin resolves the sentinel as the plain command does");
        _assertRouterEmpty();
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_swapExactOutHinted_contractBalance_spendsTheWholeRouterBalanceAndSplitsExactly() public {
        (uint128 quoted,,,) = quoter.quoteAmountOut(address(pair), address(token0), FUNDED);
        uint128 amountOut = quoted / 2;
        uint256 snapshot = vm.snapshotState();
        (uint256 literalPaid, uint256 literalRefund) =
            _fundedSwapOutSplit(_swapOutInput(FUNDED, amountOut, _transfer()));
        vm.revertToState(snapshot);

        (uint256 paid, uint256 refund) = _fundedSwapOutSplit(_swapOutInput(CONTRACT_BALANCE, amountOut, _transfer()));

        assertEq(paid, amountOut, "the recipient receives exactly the request");
        assertEq(paid, literalPaid, "the request matches the literal twin");
        assertGt(refund, 0, "the surplus is refunded to the locker");
        assertEq(refund, literalRefund, "the sentinel swaps exactly the Router's balance");
        _assertRouterEmpty();
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_hintedSwaps_contractBalanceWithAnyPaymentButTransfer_revertContractBalanceRequiresTransfer() public {
        token0.mint(address(router), FUNDED);
        IUniPoolModule.PaymentType[3] memory payments = [
            IUniPoolModule.PaymentType.None, IUniPoolModule.PaymentType.TransferFrom, IUniPoolModule.PaymentType.Permit2
        ];
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.transfer.selector), 0);
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.transferFrom.selector), 0);
        vm.expectCall(address(token1), abi.encodeWithSelector(IERC20.transfer.selector), 0);
        vm.expectCall(address(permit2), "", 0);
        for (uint256 i; i < payments.length; ++i) {
            vm.expectRevert(IUniPoolRouter.RouterContractBalanceRequiresTransfer.selector);
            _runOne(SWAP_IN_HINTED, _hinted(_swapInInput(CONTRACT_BALANCE, payments[i])));

            vm.expectRevert(IUniPoolRouter.RouterContractBalanceRequiresTransfer.selector);
            _runOne(SWAP_OUT_HINTED, _hinted(_swapOutInput(CONTRACT_BALANCE, EXACT_OUT, payments[i])));
        }
    }

    function test_hintedSwaps_amountOf128BitsOrMoreThatIsNotTheSentinel_revertOverflow() public {
        uint256[3] memory amounts = [uint256(type(uint128).max) + 1, CONTRACT_BALANCE - 1, CONTRACT_BALANCE + 1];
        IUniPoolModule.PaymentType[2] memory payments = [_transfer(), IUniPoolModule.PaymentType.TransferFrom];
        for (uint256 i; i < amounts.length; ++i) {
            for (uint256 k; k < payments.length; ++k) {
                vm.expectRevert(SafeCastLib.Overflow.selector);
                _runOne(SWAP_IN_HINTED, _hinted(_swapInInput(amounts[i], payments[k])));

                vm.expectRevert(SafeCastLib.Overflow.selector);
                _runOne(SWAP_OUT_HINTED, _hinted(_swapOutInput(amounts[i], EXACT_OUT, payments[k])));
            }
        }
    }

    function test_hintedSwaps_contractBalanceOnAnEmptyRouter_revertExactlyLikeALiteralZero() public {
        uint256[2] memory amounts = [uint256(0), CONTRACT_BALANCE];
        for (uint256 i; i < amounts.length; ++i) {
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
            _runOne(SWAP_IN_HINTED, _hinted(_swapInInput(amounts[i], _transfer())));

            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
            _runOne(SWAP_OUT_HINTED, _hinted(_swapOutInput(amounts[i], EXACT_OUT, _transfer())));
        }
    }

    function _fundedSwapInDelivered(bytes1 command, bytes memory swapInput) internal returns (uint256 delivered_) {
        uint256 before = token1.balanceOf(user);
        _runFunded(command, swapInput);
        delivered_ = token1.balanceOf(user) - before;
    }

    function _fundedSwapOutSplit(bytes memory swapInput) internal returns (uint256 paid_, uint256 refund_) {
        uint256 recipientBefore = token1.balanceOf(recipient);
        uint256 userBefore = token1.balanceOf(user);
        _runFunded(SWAP_OUT_HINTED, _hinted(swapInput));
        paid_ = token1.balanceOf(recipient) - recipientBefore;
        refund_ = token1.balanceOf(user) - userBefore;
    }

    function _runFunded(bytes1 command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(FUNDED));
        inputs[1] = input;
        vm.prank(user);
        router.execute(abi.encodePacked(PULL, command), inputs);
    }

    function _runOne(bytes1 command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        vm.prank(user);
        router.execute(abi.encodePacked(command), inputs);
    }

    function _hinted(bytes memory input) internal pure returns (bytes memory input_) {
        input_ = abi.encodePacked(input, HINTS);
    }

    function _transfer() internal pure returns (IUniPoolModule.PaymentType payment_) {
        payment_ = IUniPoolModule.PaymentType.Transfer;
    }

    function _swapInInput(uint256 amountIn, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(amountIn, uint128(0), _path(address(token0), address(token1)), MSG_SENDER, payment);
    }

    function _swapOutInput(uint256 amountIn, uint128 amountOut, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(amountIn, amountOut, _path(address(token0), address(token1)), recipient, payment);
    }

    function _assertRouterEmpty() internal view {
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        assertEq(token0.allowance(address(router), address(pair)), 0, "no allowance outlives the command");
    }
}
