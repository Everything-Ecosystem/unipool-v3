// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { AggregatorLib } from "../../../src/UniPoolRouter/libraries/AggregatorLib.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { MockAggregator } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

/// @title Route-running aggregator
/// @notice A venue shaped like Enso: a route is a list of calls the batch author wrote, the approved pull of `tokenIn`
/// one of them, so what moves on the Router's balances during the leg is the author's choice.
contract RouteRunningAggregator {
    /// @notice Runs each call of the route in order, re-raising the first failure's revert data verbatim.
    /// @param targets The contracts the route calls.
    /// @param calls The calldata of each call.
    function run(address[] calldata targets, bytes[] calldata calls) external payable {
        for (uint256 i; i < targets.length; ++i) {
            (bool ok, bytes memory returnData) = targets[i].call(calls[i]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(returnData, 32), mload(returnData))
                }
            }
        }
    }
}

/// @title Lying token
/// @notice A token whose `balanceOf` answers whatever it was last told, for every holder, and whose `approve` always
/// succeeds: the only two calls the library makes on a token.
contract LyingToken {
    uint256 internal balance;

    /// @notice Sets the balance every holder is reported to have.
    /// @param balance_ The reported balance.
    function setBalance(uint256 balance_) external {
        balance = balance_;
    }

    /// @return balance_ The reported balance, whoever asks about whom.
    function balanceOf(address) external view returns (uint256 balance_) {
        balance_ = balance;
    }

    /// @return ok_ Always true.
    function approve(address, uint256) external pure returns (bool ok_) {
        ok_ = true;
    }
}

/// @title Self-destructing payer
/// @notice Hands its whole native balance to a recipient by `SELFDESTRUCT`, the one transfer no `receive` can refuse.
contract SelfDestructingPayer {
    /// @notice Pays `recipient` and destroys the contract.
    /// @param recipient The address the balance is forced onto.
    function pay(address recipient) external {
        selfdestruct(payable(recipient));
    }
}

contract NordsternSwapTest is UniPoolRouterFixture {
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    address internal constant ADDRESS_THIS = ActionConstants.ADDRESS_THIS;
    address internal constant NATIVE = AggregatorLib.NATIVE_ASSET;

    bytes internal constant NORDSTERN = abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)));
    bytes internal constant ENSO = abi.encodePacked(bytes1(uint8(Commands.ENSO_SWAP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant NORDSTERN_TOLERATED =
        abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)) | Commands.FLAG_ALLOW_REVERT);

    MockAggregator internal nordstern;

    function setUp() public override {
        super.setUp();
        nordstern = new MockAggregator();
        router.setNordstern(address(nordstern));
    }

    function test_nordsternSwap_paysTheUserDirectlyWhenQuotedFromUser_andTheSwapMeasuresNoOutput() public {
        token0.mint(address(router), 10e18);
        token1.mint(address(nordstern), 4e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, trader));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, data);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(nordstern), 10e18, 0);
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);

        assertEq(token0.balanceOf(address(router)), 0, "the input left the router");
        assertEq(token1.balanceOf(trader), 4e18, "the output landed straight on the user");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stranded on the router");
        assertEq(token0.allowance(address(router), address(nordstern)), 0, "the approval was reset");
    }

    function test_nordsternSwap_paysTheRouterWhenQuotedFromRouter_andATrailingSweepDeliversIt() public {
        token0.mint(address(router), 10e18);
        token1.mint(address(nordstern), 4e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, address(router)));
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(address(token0), address(token1), 0, data);
        inputs[1] = abi.encode(address(token1), MSG_SENDER, uint256(0), uint256(0));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(nordstern), 10e18, 4e18);
        vm.prank(trader);
        router.execute(abi.encodePacked(NORDSTERN, SWEEP), inputs);

        assertEq(token1.balanceOf(trader), 4e18, "the swept output reached the initiator");
        assertEq(token0.allowance(address(router), address(nordstern)), 0, "the approval was reset");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
    }

    function test_nordsternSwap_measuresTheRoutesOwnDeltasOverAPreExistingRouterBalance() public {
        token0.mint(address(router), 25e18);
        token1.mint(address(router), 7e18);
        token1.mint(address(nordstern), 4e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, address(router)));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, data);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(nordstern), 10e18, 4e18);
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);

        assertEq(token0.balanceOf(address(router)), 15e18, "the route pulled its own input only");
        assertEq(token1.balanceOf(address(router)), 11e18, "the route's output sits on top of the old balance");
    }

    function test_nordsternSwap_aFailedRouteUnderTheAllowRevertFlagIsSkippedWhole() public {
        token0.mint(address(router), 10e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, address(router)));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, data);

        vm.prank(trader);
        router.execute(NORDSTERN_TOLERATED, inputs);

        assertEq(token0.balanceOf(address(router)), 10e18, "the skipped leg's pull was rolled back");
        assertEq(token1.balanceOf(address(router)), 0, "the skipped leg's output was rolled back");
        assertEq(token0.allowance(address(router), address(nordstern)), 0, "no approval survives the skipped leg");
    }

    function test_nordsternSwap_revertsWhen_tokenInIsTokenOut() public {
        token0.mint(address(router), 10e18);
        token0.mint(address(nordstern), 10e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token0), 10e18, address(router)));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token0), 0, data);

        vm.expectRevert(AggregatorLib.AggregatorLibSameToken.selector);
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_revertsWhen_theInputsCarryTheFormerLayout() public {
        token0.mint(address(router), 10e18);
        token1.mint(address(nordstern), 4e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, address(router)));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), uint256(0), data);

        vm.expectRevert();
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);

        assertEq(token0.balanceOf(address(router)), 10e18, "nothing moved");
    }

    function test_nordsternSwap_revertsWhen_theRouteFailsWithACustomError() public {
        token0.mint(address(router), 10e18);
        bytes memory data = abi.encodeCall(MockAggregator.revertCustom, ());
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, data);

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorLib.AggregatorLibSwapFailed.selector,
                abi.encodeWithSelector(MockAggregator.MockAggregatorCustomError.selector)
            )
        );
        router.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_revertsWhen_unwired() public {
        UniPoolRouter bare = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(0), address(0)
        );
        assertEq(bare.getNordstern(), address(0), "nordstern starts unwired");
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(0), address(0), 0, bytes(""));

        vm.expectRevert(IUniPoolRouter.RouterNordsternNotWired.selector);
        bare.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_theAggregatorTargetIsNeverAPerCallParameter() public {
        token0.mint(address(router), 20e18);
        token1.mint(address(enso), 4e18);
        token1.mint(address(nordstern), 4e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, address(router)));

        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(address(token0), address(token1), 0, data);
        inputs[1] = _input(address(token0), address(token1), 0, data);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(address(this), address(token0), address(token1), address(enso), 10e18, 4e18);
        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(
            address(this), address(token0), address(token1), address(nordstern), 10e18, 4e18
        );
        router.execute(abi.encodePacked(ENSO, NORDSTERN), inputs);

        assertEq(token0.balanceOf(address(enso)), 10e18, "enso pulled exactly its own leg, not the other's");
        assertEq(token0.balanceOf(address(nordstern)), 10e18, "nordstern pulled exactly its own leg, not the other's");
        assertEq(token1.balanceOf(address(router)), 8e18, "both payouts landed on the router");
    }

    function test_nordsternSwap_nativeOutToTheRouterReverts() public {
        vm.deal(address(nordstern), 1 ether);
        token0.mint(address(router), 10e18);
        bytes memory data = abi.encodeCall(MockAggregator.mockSwapNativeOut, (address(router), 1 ether));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), NATIVE, 0, data);

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorLib.AggregatorLibSwapFailed.selector,
                abi.encodeWithSelector(IUniPoolRouter.RouterInvalidEthSender.selector)
            )
        );
        router.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_nativeOutToTheUser_measuresNoOutput() public {
        vm.deal(address(nordstern), 2 ether);
        token0.mint(address(router), 10e18);
        bytes memory data = abi.encodeCall(MockAggregator.mockSwapNativeOut, (trader, 1 ether));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), NATIVE, 0, data);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), NATIVE, address(nordstern), 0, 0);
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);
        assertEq(trader.balance, 1 ether, "the user received the native output");
    }

    function test_nordsternSwap_nativeIn_forwardsValueWithNoApproval() public {
        vm.deal(trader, 5e18);
        token1.mint(address(nordstern), 4e18);
        bytes memory data = abi.encodeCall(MockAggregator.mockSwapNativeIn, (address(token1), 4e18, address(router)));
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(NATIVE, address(token1), 5e18, data);
        inputs[1] = abi.encode(address(token1), MSG_SENDER, uint256(0), uint256(0));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, NATIVE, address(token1), address(nordstern), 5e18, 4e18);
        vm.prank(trader);
        router.execute{ value: 5e18 }(abi.encodePacked(NORDSTERN, SWEEP), inputs);

        assertEq(address(nordstern).balance, 5e18, "nordstern received the native value");
        assertEq(token1.balanceOf(trader), 4e18, "the user received the output");
        assertEq(address(router).balance, 0, "no native value left on the router");
    }

    function test_nordsternSwap_aBridgeLegNamesNativeOut_andTheForwardedFeeIsNotItsOutput() public {
        vm.deal(trader, 2e15);
        token0.mint(address(router), 20e18);
        bytes memory data = abi.encodeCall(MockAggregator.mockBridge, (address(token0), 10e18));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), NATIVE, 1e15, data);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), NATIVE, address(nordstern), 10e18, 0);
        vm.prank(trader);
        router.execute{ value: 1e15 }(NORDSTERN, inputs);

        assertEq(address(nordstern).balance, 1e15, "the bridge kept its fee");
        assertEq(token0.balanceOf(address(nordstern)), 10e18, "the bridge pulled the input");
        assertEq(address(router).balance, 0, "no native value left on the router");
    }

    function test_nordsternSwap_nativeOut_revertsWithTheRoutesFailureWhen_ethValueExceedsTheRoutersBalance() public {
        token0.mint(address(router), 10e18);
        bytes memory data = abi.encodeCall(MockAggregator.mockBridge, (address(token0), 10e18));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), NATIVE, 1, data);

        vm.expectRevert(abi.encodeWithSelector(AggregatorLib.AggregatorLibSwapFailed.selector, bytes("")));
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_nativeOutForcedOntoTheRouterBySelfdestruct_isMeasuredAndSwept() public {
        RouteRunningAggregator venue = new RouteRunningAggregator();
        router.setNordstern(address(venue));
        SelfDestructingPayer payer = new SelfDestructingPayer();
        vm.deal(address(payer), 1 ether);
        address[] memory targets = new address[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = address(payer);
        calls[0] = abi.encodeCall(SelfDestructingPayer.pay, (address(router)));
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(address(token0), NATIVE, 0, abi.encodeCall(RouteRunningAggregator.run, (targets, calls)));
        inputs[1] = abi.encode(address(0), MSG_SENDER, uint256(0), uint256(0));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), NATIVE, address(venue), 0, 1 ether);
        vm.prank(trader);
        router.execute(abi.encodePacked(NORDSTERN, SWEEP), inputs);

        assertEq(trader.balance, 1 ether, "the forced native output was swept to the initiator");
        assertEq(address(router).balance, 0, "nothing stranded on the router");
    }

    function test_nordsternSwap_theEventIsTheInitiatorsSelfReport_aNoOpRouteEmitsZeroAmounts() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, abi.encodeCall(MockAggregator.noopSwap, ()));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(nordstern), 0, 0);
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_theEventIsTheInitiatorsSelfReport_aLyingTokenOutWritesAnyAmountOut() public {
        RouteRunningAggregator venue = new RouteRunningAggregator();
        router.setNordstern(address(venue));
        LyingToken lying = new LyingToken();
        address[] memory targets = new address[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = address(lying);
        calls[0] = abi.encodeCall(LyingToken.setBalance, (1e30));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            _input(address(token0), address(lying), 0, abi.encodeCall(RouteRunningAggregator.run, (targets, calls)));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(lying), address(venue), 0, 1e30);
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_theEventIsTheInitiatorsSelfReport_aLyingTokenInWritesAnyAmountIn() public {
        RouteRunningAggregator venue = new RouteRunningAggregator();
        router.setNordstern(address(venue));
        LyingToken lying = new LyingToken();
        lying.setBalance(5e30);
        address[] memory targets = new address[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = address(lying);
        calls[0] = abi.encodeCall(LyingToken.setBalance, (0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            _input(address(lying), address(token1), 0, abi.encodeCall(RouteRunningAggregator.run, (targets, calls)));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(lying), address(token1), address(venue), 5e30, 0);
        vm.prank(trader);
        router.execute(NORDSTERN, inputs);
    }

    function test_nordsternSwap_theEventIsTheInitiatorsSelfReport_aWashLegOnThePairsTokensWritesAnyPriceForGasOnly()
        public
    {
        RouteRunningAggregator venue = new RouteRunningAggregator();
        router.setNordstern(address(venue));
        token0.mint(trader, 1e18);
        token1.mint(trader, 1000e18);
        vm.startPrank(trader);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(venue), type(uint256).max);
        vm.stopPrank();

        address[] memory targets = new address[](2);
        bytes[] memory calls = new bytes[](2);
        targets[0] = address(token0);
        calls[0] = abi.encodeCall(token0.transferFrom, (address(router), trader, 1e18));
        targets[1] = address(token1);
        calls[1] = abi.encodeCall(token1.transferFrom, (trader, address(router), 1000e18));
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = abi.encode(address(token0), ADDRESS_THIS, uint160(1e18));
        inputs[1] =
            _input(address(token0), address(token1), 0, abi.encodeCall(RouteRunningAggregator.run, (targets, calls)));
        inputs[2] = abi.encode(address(token1), MSG_SENDER, uint256(0), uint256(0));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(venue), 1e18, 1000e18);
        vm.prank(trader);
        router.execute(abi.encodePacked(PULL, NORDSTERN, SWEEP), inputs);

        assertEq(token0.balanceOf(trader), 1e18, "the 'input' came straight back to the author");
        assertEq(token1.balanceOf(trader), 1000e18, "the 'output' was the author's own stock, swept back");
        assertEq(token0.balanceOf(address(router)) + token1.balanceOf(address(router)), 0, "the router keeps nothing");
        assertEq(token0.allowance(address(router), address(venue)), 0, "the approval was reset");
    }

    function _input(address tokenIn, address tokenOut, uint256 ethValue, bytes memory data)
        internal
        pure
        returns (bytes memory input_)
    {
        input_ = abi.encode(tokenIn, tokenOut, ethValue, data);
    }
}
