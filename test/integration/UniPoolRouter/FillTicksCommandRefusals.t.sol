// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { TickFill } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { MockFlashSource } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract FillTicksCommandRefusalsTest is UniPoolRouterFixture {
    bytes1 internal constant FILL_TICKS = bytes1(uint8(Commands.UNIPOOL_FILL_TICKS));
    bytes1 internal constant PULL = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM));
    bytes1 internal constant SWEEP = bytes1(uint8(Commands.SWEEP));

    uint256 internal constant CONTRACT_BALANCE = ActionConstants.CONTRACT_BALANCE;
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    IUniPoolModule.PaymentType internal constant PULLED = IUniPoolModule.PaymentType.TransferFrom;
    IUniPoolModule.PaymentType internal constant HELD = IUniPoolModule.PaymentType.Transfer;

    uint128 internal constant WALL = 50_000e18;
    uint128 internal constant SMALL_WALL = 1000e18;
    uint128 internal constant FILL_IN = 1000e18;
    uint128 internal constant OVERSIZED_FILL_IN = 10_000e18;
    uint128 internal constant FUNDED = 12_345_678_901_234_567_890_123;

    IUniPoolPair internal p;
    address internal user = makeAddr("user");
    address internal maker = makeAddr("maker");
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));
        token0.mint(user, 10_000_000e18);
        vm.startPrank(user);
        token0.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        token1.mint(maker, 10_000_000e18);
        vm.prank(maker);
        token1.approve(address(pair), type(uint256).max);
    }

    function test_fillTicks_nonFactoryPair_revertsInvalidPairBeforeAnyTransfer() public {
        int24 tick = _placeToken1Wall(WALL);
        address fake = address(new MockFlashSource(IERC20(address(token0)), IERC20(address(token1)), 0));

        vm.expectCall(fake, abi.encodeWithSelector(MockFlashSource.getTokens.selector), 0);
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.transferFrom.selector), 0);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        _run(FILL_TICKS, _fillsInput(fake, tick, FILL_IN, 0, MSG_SENDER, PULLED));
    }

    function test_fillTicks_contractBalanceWithAnyPaymentButTransfer_revertsContractBalanceRequiresTransfer() public {
        int24 tick = _placeToken1Wall(WALL);
        token0.mint(address(router), FILL_IN);
        IUniPoolModule.PaymentType[3] memory payments =
            [IUniPoolModule.PaymentType.None, PULLED, IUniPoolModule.PaymentType.Permit2];

        for (uint256 i; i < payments.length; ++i) {
            vm.expectRevert(IUniPoolRouter.RouterContractBalanceRequiresTransfer.selector);
            _run(FILL_TICKS, _fillsInput(address(pair), tick, CONTRACT_BALANCE, 0, MSG_SENDER, payments[i]));
        }
    }

    function test_fillTicks_amountOf128BitsOrMoreThatIsNotTheSentinel_revertsOverflow() public {
        int24 tick = _placeToken1Wall(WALL);
        token0.mint(user, type(uint128).max);
        uint256[3] memory amounts = [uint256(type(uint128).max) + 1, CONTRACT_BALANCE - 1, CONTRACT_BALANCE + 1];
        IUniPoolModule.PaymentType[2] memory payments = [HELD, PULLED];

        for (uint256 i; i < amounts.length; ++i) {
            for (uint256 k; k < payments.length; ++k) {
                vm.expectRevert(SafeCastLib.Overflow.selector);
                _run(FILL_TICKS, _fillsInput(address(pair), tick, amounts[i], 0, MSG_SENDER, payments[k]));
            }
        }

        uint256 token1Before = token1.balanceOf(user);
        _run(FILL_TICKS, _fillsInput(address(pair), tick, type(uint128).max, 0, MSG_SENDER, PULLED));
        assertGt(token1.balanceOf(user), token1Before, "the largest 128-bit amount is offered to the wall");
    }

    function test_fillTicks_paymentNone_revertsInvalidPaymentType() public {
        int24 tick = _placeToken1Wall(WALL);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _run(FILL_TICKS, _fillsInput(address(pair), tick, FILL_IN, 0, MSG_SENDER, IUniPoolModule.PaymentType.None));
    }

    function test_fillTicks_refusedByThePair_abortsTheBatchUnflaggedAndIsSkippedUnderAllowRevert() public {
        int24 tick = _placeToken1Wall(WALL);
        (uint128 quotedOut,) = p.quoteFillTick(false, tick, FILL_IN);
        token0.mint(address(router), FUNDED);
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 userToken1Before = token1.balanceOf(user);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _fillsInput(address(pair), tick, FILL_IN, quotedOut + 1, MSG_SENDER, PULLED);
        inputs[1] = abi.encode(address(token0), recipient, uint256(0), uint256(0));

        vm.prank(user);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        router.execute(abi.encodePacked(FILL_TICKS, SWEEP), inputs);

        vm.prank(user);
        router.execute(abi.encodePacked(FILL_TICKS | Commands.FLAG_ALLOW_REVERT, SWEEP), inputs);

        assertEq(token0.balanceOf(recipient), FUNDED, "the next command ran, on the balance the batch started with");
        assertEq(token0.balanceOf(user), userToken0Before, "the skipped fill's pull was rolled back");
        assertEq(token1.balanceOf(user), userToken1Before, "the skipped fill paid nothing");
        assertEq(token0.allowance(address(router), address(pair)), 0, "no allowance outlives the skipped command");
    }

    function test_fillTicks_contractBalance_offersTheWholeRouterBalance() public {
        int24 tick = _placeToken1Wall(WALL);
        (uint128 quotedOut, uint128 quotedUsed) = p.quoteFillTick(false, tick, FUNDED);
        assertEq(quotedUsed, FUNDED, "setup: the wall absorbs the whole balance");
        uint256 userToken1Before = token1.balanceOf(user);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(FUNDED));
        inputs[1] = _fillsInput(address(pair), tick, CONTRACT_BALANCE, quotedOut, MSG_SENDER, HELD);

        vm.prank(user);
        router.execute(abi.encodePacked(PULL, FILL_TICKS), inputs);

        assertEq(token1.balanceOf(user) - userToken1Before, quotedOut, "the locker receives the whole balance's fill");
        _assertRouterClean();
    }

    function test_fillTicks_addressThisRecipient_keepsTheOutputForTheNextCommand() public {
        int24 tick = _placeToken1Wall(WALL);
        (uint128 quotedOut,) = p.quoteFillTick(false, tick, FILL_IN);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _fillsInput(address(pair), tick, FILL_IN, 0, ActionConstants.ADDRESS_THIS, PULLED);
        inputs[1] = abi.encode(address(token1), recipient, uint256(quotedOut), uint256(0));

        vm.prank(user);
        router.execute(abi.encodePacked(FILL_TICKS, SWEEP), inputs);

        assertEq(token1.balanceOf(recipient), quotedOut, "the next command spends the fills' output");
        _assertRouterClean();
    }

    function test_fillTicks_amountInAboveTheWall_theUnusedInputStaysOnTheRouterWithNoAllowanceLeft() public {
        int24 tick = _placeToken1Wall(SMALL_WALL);
        (, uint128 quotedUsed) = p.quoteFillTick(false, tick, OVERSIZED_FILL_IN);
        assertLt(quotedUsed, OVERSIZED_FILL_IN, "setup: the wall cannot absorb the whole offer");

        _run(FILL_TICKS, _fillsInput(address(pair), tick, OVERSIZED_FILL_IN, 0, MSG_SENDER, PULLED));

        assertEq(
            token0.balanceOf(address(router)),
            OVERSIZED_FILL_IN - quotedUsed,
            "the unused input is the batch's to sweep"
        );
        assertEq(token0.allowance(address(router), address(pair)), 0, "no allowance outlives the command");
    }

    function _run(bytes1 command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        vm.prank(user);
        router.execute(abi.encodePacked(command), inputs);
    }

    function _fillsInput(
        address target,
        int24 tick,
        uint256 amountIn,
        uint128 amountOut,
        address to,
        IUniPoolModule.PaymentType payment
    ) internal pure returns (bytes memory input_) {
        TickFill[] memory fills = new TickFill[](1);
        fills[0] = TickFill({ tick: tick, amountOut: amountOut });
        input_ = abi.encode(target, false, amountIn, fills, to, payment);
    }

    function _placeToken1Wall(uint128 wall) internal returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        ) + 10;
        vm.prank(maker);
        pair.placeOrder(false, tick_, wall, false, maker);
    }

    function _assertRouterClean() internal view {
        assertEq(token0.balanceOf(address(router)), 0, "the router ends without token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends without token1");
        assertEq(token0.allowance(address(router), address(pair)), 0, "no allowance outlives the command");
    }
}
