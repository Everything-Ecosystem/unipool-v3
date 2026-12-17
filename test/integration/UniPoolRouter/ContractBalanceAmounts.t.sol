// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { FillTickParams, Order } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPair;

contract UniPoolRouterContractBalanceTest is UniPoolRouterFixture {
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_OUT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));
    bytes internal constant ADD = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
    bytes internal constant REMOVE = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY)));
    bytes internal constant LEND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LEND)));
    bytes internal constant PLACE_ORDER = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_ORDER)));
    bytes internal constant PLACE_LIQUIDITY = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_LIQUIDITY)));
    bytes internal constant FILL_TICK = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FILL_TICK)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint256 internal constant CONTRACT_BALANCE = ActionConstants.CONTRACT_BALANCE;
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    uint128 internal constant FUNDED = 12_345_678_901_234_567_890_123;
    uint128 internal constant LITERAL = FUNDED / 3;
    uint128 internal constant WALL = 50_000e18;
    uint256 internal constant VR_SLACK = 1e18;

    IUniPoolPair internal p;
    IERC20 internal lpToken;
    address internal user = makeAddr("user");
    address internal maker = makeAddr("maker");
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));
        lpToken = lpOf(address(pair));

        _fund(user);
        _fund(maker);
        uint256 lpShare = lpToken.balanceOf(lp) / 10;
        vm.prank(lp);
        lpToken.transfer(user, lpShare);
        vm.startPrank(user);
        lpToken.approve(address(router), type(uint256).max);
        lpToken.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_swapExactIn_contractBalance_spendsTheWholeRouterBalance() public {
        uint256 snapshot = vm.snapshotState();
        uint256 literalOut = _swapInDelivered(_swapInInput(FUNDED, IUniPoolModule.PaymentType.Transfer));
        vm.revertToState(snapshot);

        uint256 sentinelOut = _swapInDelivered(_swapInInput(CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer));

        assertGt(sentinelOut, 0, "the swap delivered");
        assertEq(sentinelOut, literalOut, "the sentinel swaps exactly the Router's balance");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_swapExactIn_literalAmount_spendsOnlyTheLiteral() public {
        _runFunded(token0, FUNDED, SWAP_IN, _swapInInput(LITERAL, IUniPoolModule.PaymentType.Transfer));

        assertEq(token0.balanceOf(address(router)), FUNDED - LITERAL, "the rest of the balance stays on the Router");
    }

    function test_swapExactOut_contractBalance_spendsTheWholeRouterBalanceAndSplitsExactly() public {
        (uint128 quoted,,,) = quoter.quoteAmountOut(address(pair), address(token0), FUNDED);
        uint128 amountOut = quoted / 2;
        uint256 snapshot = vm.snapshotState();
        (uint256 literalPaid, uint256 literalRefund) =
            _swapOutSplit(_swapOutInput(FUNDED, amountOut, IUniPoolModule.PaymentType.Transfer));
        vm.revertToState(snapshot);

        (uint256 paid, uint256 refund) =
            _swapOutSplit(_swapOutInput(CONTRACT_BALANCE, amountOut, IUniPoolModule.PaymentType.Transfer));

        assertEq(paid, amountOut, "the recipient receives exactly the request");
        assertEq(paid, literalPaid, "the request matches the literal twin");
        assertGt(refund, 0, "the surplus is refunded to the locker");
        assertEq(refund, literalRefund, "the sentinel swaps exactly the Router's balance");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_swapExactOut_literalAmount_spendsOnlyTheLiteral() public {
        (uint128 quoted,,,) = quoter.quoteAmountOut(address(pair), address(token0), LITERAL);

        _runFunded(token0, FUNDED, SWAP_OUT, _swapOutInput(LITERAL, quoted / 2, IUniPoolModule.PaymentType.Transfer));

        assertEq(token0.balanceOf(address(router)), FUNDED - LITERAL, "the rest of the balance stays on the Router");
    }

    function test_addLiquidity_contractBalance_depositsTheWholeRouterBalances() public {
        uint256 snapshot = vm.snapshotState();
        (uint256 literalMinted, uint256 literalSpent0, uint256 literalSpent1) =
            _addAndSweep(_addInput(2 * uint256(FUNDED), FUNDED, IUniPoolModule.PaymentType.Transfer));
        vm.revertToState(snapshot);

        (uint256 minted, uint256 spent0, uint256 spent1) =
            _addAndSweep(_addInput(CONTRACT_BALANCE, CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer));

        assertGt(minted, 0, "the deposit minted LP");
        assertEq(minted, literalMinted, "the sentinel deposits exactly the Router's balances");
        assertEq(spent0, literalSpent0, "token0 spent matches the literal twin");
        assertEq(spent1, literalSpent1, "token1 spent matches the literal twin");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_addLiquidity_contractBalanceBelowTheWholeSidesMinimum_revertsSlippageTooHigh() public {
        (uint256 basis0, uint256 basis1) = p.previewMintBasis();
        assertLe(2 * uint256(FUNDED) * basis1 / basis0, FUNDED, "token0 is the side deposited whole");

        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _pullInput(token0, 2 * uint256(FUNDED));
        inputs[1] = _pullInput(token1, FUNDED);
        inputs[2] = _addInput(CONTRACT_BALANCE, CONTRACT_BALANCE, 2 * FUNDED + 1, IUniPoolModule.PaymentType.Transfer);
        vm.prank(user);
        vm.expectRevert(IUniPoolModule.UniPoolModuleSlippageTooHigh.selector);
        OrderBook.routerExecute(router, abi.encodePacked(PULL, PULL, ADD), inputs);
    }

    function test_addLiquidity_literalAmounts_spendOnlyTheLiterals() public {
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _pullInput(token0, 2 * uint256(FUNDED));
        inputs[1] = _pullInput(token1, FUNDED);
        inputs[2] = _addInput(2 * uint256(LITERAL), LITERAL, IUniPoolModule.PaymentType.Transfer);
        _run(abi.encodePacked(PULL, PULL, ADD), inputs);

        assertGe(token0.balanceOf(address(router)), 2 * uint256(FUNDED - LITERAL), "token0 beyond the literal stays");
        assertGe(token1.balanceOf(address(router)), FUNDED - LITERAL, "token1 beyond the literal stays");
    }

    function test_removeLiquidity_contractBalance_burnsAllTheLpTheRouterHolds() public {
        uint256 held = lpToken.balanceOf(user);
        uint256 snapshot = vm.snapshotState();
        (uint256 literalOut0, uint256 literalOut1) =
            _removeFunded(held, _removeInput(held, IUniPoolModule.PaymentType.Transfer));
        vm.revertToState(snapshot);

        (uint256 out0, uint256 out1) =
            _removeFunded(held, _removeInput(CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer));

        assertGt(out0, 0, "token0 came back to the locker");
        assertEq(out0, literalOut0, "the sentinel burns exactly the Router's LP: token0");
        assertEq(out1, literalOut1, "the sentinel burns exactly the Router's LP: token1");
        assertEq(lpToken.balanceOf(address(router)), 0, "no LP stays on the Router");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_removeLiquidity_literalAmount_burnsOnlyTheLiteral() public {
        uint256 held = lpToken.balanceOf(user);

        _removeFunded(held, _removeInput(held / 3, IUniPoolModule.PaymentType.Transfer));

        assertEq(lpToken.balanceOf(address(router)), held - held / 3, "the rest of the LP stays on the Router");
    }

    function test_lend_contractBalance_suppliesTheWholeRouterBalance() public {
        uint256 snapshot = vm.snapshotState();
        vm.prank(user);
        (uint128 directShares, uint128 directAmount) = pair.lendAssets(true, FUNDED, user);
        vm.revertToState(snapshot);

        _runFunded(token0, FUNDED, LEND, _lendInput(CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer));

        (uint128 raw, uint128 shares,) = p.getSupplyPosition(user, true);
        assertEq(shares, directShares, "the locker holds the direct door's shares for the whole balance");
        assertEq(raw, directAmount, "the locker holds the direct door's principal for the whole balance");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
    }

    function test_lend_literalAmount_spendsOnlyTheLiteral() public {
        _runFunded(token0, FUNDED, LEND, _lendInput(LITERAL, IUniPoolModule.PaymentType.Transfer));

        (uint128 raw,,) = p.getSupplyPosition(user, true);
        assertEq(raw, LITERAL, "the position is the literal");
        assertEq(token0.balanceOf(address(router)), FUNDED - LITERAL, "the rest of the balance stays on the Router");
    }

    function test_placeOrder_contractBalance_restsTheWholeRouterBalance() public {
        int24 tick = _spotTick() + 10;

        _runFunded(
            token1, FUNDED, PLACE_ORDER, _orderInput(tick, CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer)
        );

        Order memory order = p.getOrder(p.getNextOrderId() - 1);
        assertEq(order.owner, user, "the locker owns the order");
        assertEq(order.inputAmount, FUNDED, "the order rests the whole balance");
        _assertRouterEmpty();
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_placeOrder_literalAmount_spendsOnlyTheLiteral() public {
        int24 tick = _spotTick() + 10;

        _runFunded(token1, FUNDED, PLACE_ORDER, _orderInput(tick, LITERAL, IUniPoolModule.PaymentType.Transfer));

        Order memory order = p.getOrder(p.getNextOrderId() - 1);
        assertEq(order.inputAmount, LITERAL, "the order rests the literal");
        assertEq(token1.balanceOf(address(router)), FUNDED - LITERAL, "the rest of the balance stays on the Router");
    }

    function test_placeLiquidity_contractBalance_restsTheWholeRouterBalance() public {
        int24 tick = _spotTick() + 10;

        _runFunded(
            token1,
            FUNDED,
            PLACE_LIQUIDITY,
            _liquidityInput(tick, CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer)
        );

        assertEq(p.getLiquidityPosition(user, tick).shares, FUNDED, "the locker's position holds the whole balance");
        assertEq(p.getFlipCell(tick).totalShares, FUNDED, "the cell's whole supply");
        _assertRouterEmpty();
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_placeLiquidity_literalAmount_spendsOnlyTheLiteral() public {
        int24 tick = _spotTick() + 10;

        _runFunded(token1, FUNDED, PLACE_LIQUIDITY, _liquidityInput(tick, LITERAL, IUniPoolModule.PaymentType.Transfer));

        assertEq(p.getLiquidityPosition(user, tick).shares, LITERAL, "the position holds the literal");
        assertEq(token1.balanceOf(address(router)), FUNDED - LITERAL, "the rest of the balance stays on the Router");
    }

    function test_fillTick_contractBalance_offersTheWholeRouterBalance() public {
        int24 tick = _placeToken1Wall();
        (uint128 quotedOut, uint128 quotedUsed) = p.quoteFillTick(false, tick, FUNDED);
        assertEq(quotedUsed, FUNDED, "the wall absorbs the whole balance");
        uint256 userToken1Before = token1.balanceOf(user);

        _runFunded(
            token0,
            FUNDED,
            FILL_TICK,
            _fillInput(tick, CONTRACT_BALANCE, quotedOut, IUniPoolModule.PaymentType.Transfer)
        );

        assertEq(token1.balanceOf(user) - userToken1Before, quotedOut, "the locker receives the whole balance's fill");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_fillTick_literalAmount_offersOnlyTheLiteral() public {
        int24 tick = _placeToken1Wall();
        (uint128 quotedOut,) = p.quoteFillTick(false, tick, LITERAL);
        uint256 userToken1Before = token1.balanceOf(user);

        _runFunded(token0, FUNDED, FILL_TICK, _fillInput(tick, LITERAL, quotedOut, IUniPoolModule.PaymentType.Transfer));

        assertEq(token1.balanceOf(user) - userToken1Before, quotedOut, "the locker receives the literal's fill");
        assertEq(token0.balanceOf(address(router)), FUNDED - LITERAL, "the rest of the balance stays on the Router");
    }

    function test_contractBalance_withAnyPaymentButTransfer_revertsForEveryCommand() public {
        int24 tick = _placeToken1Wall();
        IUniPoolModule.PaymentType[3] memory payments = [
            IUniPoolModule.PaymentType.None, IUniPoolModule.PaymentType.TransferFrom, IUniPoolModule.PaymentType.Permit2
        ];
        for (uint256 i; i < payments.length; ++i) {
            (bytes[8] memory commands, bytes[8] memory inputs) = _everyCommand(tick, CONTRACT_BALANCE, payments[i]);
            for (uint256 j; j < commands.length; ++j) {
                vm.expectRevert(IUniPoolRouter.RouterContractBalanceRequiresTransfer.selector);
                _runOne(commands[j], inputs[j]);
            }
        }
    }

    function test_amountOf128BitsOrMoreThatIsNotTheSentinel_revertsOverflowForEveryNarrowedCommand() public {
        int24 tick = _placeToken1Wall();
        uint256[3] memory amounts = [uint256(type(uint128).max) + 1, CONTRACT_BALANCE - 1, CONTRACT_BALANCE + 1];
        IUniPoolModule.PaymentType[2] memory payments =
            [IUniPoolModule.PaymentType.Transfer, IUniPoolModule.PaymentType.TransferFrom];
        for (uint256 i; i < amounts.length; ++i) {
            for (uint256 k; k < payments.length; ++k) {
                (bytes[8] memory commands, bytes[8] memory inputs) = _everyCommand(tick, amounts[i], payments[k]);
                for (uint256 j; j < commands.length; ++j) {
                    if (keccak256(commands[j]) == keccak256(REMOVE)) continue;
                    vm.expectRevert(SafeCastLib.Overflow.selector);
                    _runOne(commands[j], inputs[j]);
                }
            }
        }
    }

    function test_contractBalanceOnAnEmptyRouter_revertsExactlyLikeALiteralZero() public {
        int24 tick = _placeToken1Wall();
        (bytes[8] memory commands, bytes[8] memory zeroInputs) =
            _everyCommand(tick, 0, IUniPoolModule.PaymentType.Transfer);
        (, bytes[8] memory sentinelInputs) = _everyCommand(tick, CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer);
        for (uint256 j; j < commands.length; ++j) {
            bytes4 expected = keccak256(commands[j]) == keccak256(REMOVE)
                ? IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector
                : IUniPoolPairCore.UniPoolPairInvalidAmount.selector;
            vm.expectRevert(expected);
            _runOne(commands[j], zeroInputs[j]);
            vm.expectRevert(expected);
            _runOne(commands[j], sentinelInputs[j]);
        }
    }

    function test_contractBalanceOnAnEmptyRouter_isSkippedUnderAllowRevertWithoutMovingAnything() public {
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 userToken1Before = token1.balanceOf(user);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _swapInInput(CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer);
        inputs[1] = _lendInput(CONTRACT_BALANCE, IUniPoolModule.PaymentType.Transfer);

        _run(abi.encodePacked(SWAP_IN[0] | Commands.FLAG_ALLOW_REVERT, LEND[0] | Commands.FLAG_ALLOW_REVERT), inputs);

        (, uint128 shares,) = p.getSupplyPosition(user, true);
        assertEq(shares, 0, "no position was opened");
        assertEq(token0.balanceOf(user), userToken0Before, "no token0 moved");
        assertEq(token1.balanceOf(user), userToken1Before, "no token1 moved");
    }

    function test_widenedAmountFields_encodeASub128BitLiteralToTheLegacyBytes() public view {
        int24 tick = _spotTick() + 10;
        address[] memory path = _path(address(token0), address(token1));
        IUniPoolModule.PaymentType payment = IUniPoolModule.PaymentType.TransferFrom;

        assertEq(
            abi.encode(uint256(FUNDED), uint128(0), path, MSG_SENDER, payment),
            abi.encode(FUNDED, uint128(0), path, MSG_SENDER, payment),
            "swap tuple"
        );
        assertEq(
            abi.encode(address(pair), true, uint256(FUNDED), MSG_SENDER, payment),
            abi.encode(address(pair), true, FUNDED, MSG_SENDER, payment),
            "lend tuple"
        );
        assertEq(
            abi.encode(address(pair), false, tick, uint256(FUNDED), false, MSG_SENDER, payment),
            abi.encode(address(pair), false, tick, FUNDED, false, MSG_SENDER, payment),
            "order tuple"
        );
        assertEq(
            _fillInput(tick, FUNDED, 1, payment),
            abi.encode(
                address(pair),
                FillTickParams({ isToken0Out: false, tick: tick, amountIn: FUNDED, amountOut: 1, to: MSG_SENDER }),
                payment
            ),
            "fill tuple against the core's struct"
        );
        assertEq(
            _addInput(FUNDED, LITERAL, payment),
            abi.encode(
                address(pair),
                address(token0),
                address(token1),
                FUNDED,
                LITERAL,
                uint128(0),
                uint128(0),
                VR_SLACK,
                VR_SLACK,
                MSG_SENDER,
                payment
            ),
            "add-liquidity tuple"
        );
    }

    function _everyCommand(int24 tick, uint256 amount, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes[8] memory commands_, bytes[8] memory inputs_)
    {
        commands_ = [SWAP_IN, SWAP_OUT, ADD, REMOVE, LEND, PLACE_ORDER, PLACE_LIQUIDITY, FILL_TICK];
        inputs_ = [
            _swapInInput(amount, payment),
            _swapOutInput(amount, 1e18, payment),
            _addInput(amount, amount, payment),
            _removeInput(amount, payment),
            _lendInput(amount, payment),
            _orderInput(tick + 1, amount, payment),
            _liquidityInput(tick + 1, amount, payment),
            _fillInput(tick, amount, 0, payment)
        ];
    }

    function _swapInDelivered(bytes memory swapInput) internal returns (uint256 delivered_) {
        uint256 before = token1.balanceOf(user);
        _runFunded(token0, FUNDED, SWAP_IN, swapInput);
        delivered_ = token1.balanceOf(user) - before;
    }

    function _swapOutSplit(bytes memory swapInput) internal returns (uint256 paid_, uint256 refund_) {
        uint256 recipientBefore = token1.balanceOf(recipient);
        uint256 userBefore = token1.balanceOf(user);
        _runFunded(token0, FUNDED, SWAP_OUT, swapInput);
        paid_ = token1.balanceOf(recipient) - recipientBefore;
        refund_ = token1.balanceOf(user) - userBefore;
    }

    function _addAndSweep(bytes memory addInput) internal returns (uint256 minted_, uint256 spent0_, uint256 spent1_) {
        uint256 lpBefore = lpToken.balanceOf(user);
        uint256 token0Before = token0.balanceOf(user);
        uint256 token1Before = token1.balanceOf(user);
        bytes[] memory inputs = new bytes[](5);
        inputs[0] = _pullInput(token0, 2 * uint256(FUNDED));
        inputs[1] = _pullInput(token1, FUNDED);
        inputs[2] = addInput;
        inputs[3] = _sweepInput(address(token0));
        inputs[4] = _sweepInput(address(token1));
        _run(abi.encodePacked(PULL, PULL, ADD, SWEEP, SWEEP), inputs);
        minted_ = lpToken.balanceOf(user) - lpBefore;
        spent0_ = token0Before - token0.balanceOf(user);
        spent1_ = token1Before - token1.balanceOf(user);
    }

    function _removeFunded(uint256 held, bytes memory removeInput) internal returns (uint256 out0_, uint256 out1_) {
        uint256 token0Before = token0.balanceOf(user);
        uint256 token1Before = token1.balanceOf(user);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _pullInput(lpToken, held);
        inputs[1] = removeInput;
        _run(abi.encodePacked(PULL, REMOVE), inputs);
        out0_ = token0.balanceOf(user) - token0Before;
        out1_ = token1.balanceOf(user) - token1Before;
    }

    function _runFunded(IERC20 token, uint256 amount, bytes memory command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _pullInput(token, amount);
        inputs[1] = input;
        _run(abi.encodePacked(PULL, command), inputs);
    }

    function _runOne(bytes memory command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        _run(command, inputs);
    }

    function _run(bytes memory commands, bytes[] memory inputs) internal {
        vm.prank(user);
        OrderBook.routerExecute(router, commands, inputs);
    }

    function _pullInput(IERC20 token, uint256 amount) internal pure returns (bytes memory input_) {
        input_ = abi.encode(address(token), ActionConstants.ADDRESS_THIS, SafeCastLib.toUint160(amount));
    }

    function _sweepInput(address token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, MSG_SENDER, uint256(0), uint256(0));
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

    function _addInput(uint256 amountA, uint256 amountB, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = _addInput(amountA, amountB, 0, payment);
    }

    function _addInput(uint256 amountA, uint256 amountB, uint128 amountAMin, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                amountADesired: amountA,
                amountBDesired: amountB,
                amountAMin: amountAMin,
                amountBMin: 0,
                vrAMaxDelta: VR_SLACK,
                vrBMaxDelta: VR_SLACK,
                to: MSG_SENDER
            }),
            payment
        );
    }

    function _removeInput(uint256 liquidity, IUniPoolModule.PaymentType payment)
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
                to: MSG_SENDER
            }),
            payment
        );
    }

    function _lendInput(uint256 assets, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(address(pair), true, assets, MSG_SENDER, payment);
    }

    function _orderInput(int24 tick, uint256 amount, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(address(pair), false, tick, amount, false, MSG_SENDER, payment);
    }

    function _liquidityInput(int24 tick, uint256 amount1, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(address(pair), tick, uint256(0), amount1, uint128(0), MSG_SENDER, payment);
    }

    function _fillInput(int24 tick, uint256 amountIn, uint128 amountOut, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(address(pair), false, tick, amountIn, amountOut, MSG_SENDER, payment);
    }

    function _placeToken1Wall() internal returns (int24 tick_) {
        tick_ = _spotTick() + 10;
        vm.prank(maker);
        pair.placeOrderTracked(false, tick_, WALL, false, maker);
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
    }

    function _assertRouterEmpty() internal view {
        MockERC20[2] memory tokens = [token0, token1];
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(tokens[i].balanceOf(address(router)), 0, "the router ends empty");
            assertEq(tokens[i].allowance(address(router), address(pair)), 0, "no allowance outlives the command");
        }
    }

    function _fund(address account) internal {
        token0.mint(account, 10_000_000e18);
        token1.mint(account, 10_000_000e18);
        vm.startPrank(account);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }
}
