// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Lock } from "@uniswap-universal-router-2/contracts/base/Lock.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { AggregatorLib } from "../../../src/UniPoolRouter/libraries/AggregatorLib.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { MaliciousAggregator, MockAggregator } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract KyberSwapTest is UniPoolRouterFixture {
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    address internal constant NATIVE = AggregatorLib.NATIVE_ASSET;

    bytes internal constant KYBER = abi.encodePacked(bytes1(uint8(Commands.KYBER_SWAP)));
    bytes internal constant NORDSTERN = abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)));
    bytes internal constant ENSO = abi.encodePacked(bytes1(uint8(Commands.ENSO_SWAP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant KYBER_TOLERATED =
        abi.encodePacked(bytes1(uint8(Commands.KYBER_SWAP)) | Commands.FLAG_ALLOW_REVERT);

    MockAggregator internal kyber;

    function setUp() public override {
        super.setUp();
        kyber = new MockAggregator();
        router.setKyber(address(kyber));
    }

    function test_kyberSwap_paysTheUserDirectlyWhenBuiltForTheUser_andTheSwapMeasuresNoOutput() public {
        token0.mint(address(router), 10e18);
        token1.mint(address(kyber), 4e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(10e18, 4e18, trader));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(kyber), 10e18, 0);
        vm.prank(trader);
        router.execute(KYBER, inputs);

        assertEq(token1.balanceOf(trader), 4e18, "the output landed straight on the user");
        assertEq(token0.balanceOf(address(router)), 0, "the input left the router");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stranded on the router");
        assertEq(token0.allowance(address(router), address(kyber)), 0, "the approval was reset");
    }

    function test_kyberSwap_paysTheRouterWhenBuiltForTheRouter_andATrailingSweepDeliversIt() public {
        token0.mint(address(router), 10e18);
        token1.mint(address(kyber), 4e18);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(10e18, 4e18, address(router)));
        inputs[1] = abi.encode(address(token1), MSG_SENDER, uint256(4e18), uint256(0));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(kyber), 10e18, 4e18);
        vm.prank(trader);
        router.execute(abi.encodePacked(KYBER, SWEEP), inputs);

        assertEq(token1.balanceOf(trader), 4e18, "the swept output reached the initiator");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        assertEq(token0.allowance(address(router), address(kyber)), 0, "the approval was reset");
    }

    function test_kyberSwap_revertsWhen_theTrailingSweepFindsOneWeiLessThanItsMinimum() public {
        token0.mint(address(router), 10e18);
        token1.mint(address(kyber), 4e18);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(10e18, 4e18, address(router)));
        inputs[1] = abi.encode(address(token1), MSG_SENDER, uint256(4e18 + 1), uint256(0));

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(KYBER, SWEEP), inputs);

        assertEq(token0.balanceOf(address(router)), 10e18, "the input is back on the router");
        assertEq(token1.balanceOf(address(kyber)), 4e18, "the output never left kyber");
        assertEq(token1.balanceOf(trader), 0, "the user received nothing");
    }

    function test_kyberSwap_revertsWhen_theRouteRefusesAnOutputUnderItsMinimum() public {
        token0.mint(address(router), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(
            address(token0),
            address(token1),
            0,
            abi.encodeCall(MockAggregator.revertWithMessage, ("Return amount is not enough"))
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorLib.AggregatorLibSwapFailed.selector,
                abi.encodeWithSignature("Error(string)", "Return amount is not enough")
            )
        );
        vm.prank(trader);
        router.execute(KYBER, inputs);
    }

    function test_kyberSwap_revertsWhen_theRouteFailsWithACustomError() public {
        token0.mint(address(router), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, abi.encodeCall(MockAggregator.revertCustom, ()));

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorLib.AggregatorLibSwapFailed.selector,
                abi.encodeWithSelector(MockAggregator.MockAggregatorCustomError.selector)
            )
        );
        vm.prank(trader);
        router.execute(KYBER, inputs);
    }

    function test_kyberSwap_aFailedRouteUnderTheAllowRevertFlagIsSkippedWhole() public {
        token0.mint(address(router), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(10e18, 4e18, address(router)));

        vm.prank(trader);
        router.execute(KYBER_TOLERATED, inputs);

        assertEq(token0.balanceOf(address(router)), 10e18, "the skipped leg's pull was rolled back");
        assertEq(token1.balanceOf(address(router)), 0, "the skipped leg's output was rolled back");
        assertEq(token0.allowance(address(router), address(kyber)), 0, "no approval survives the skipped leg");
    }

    function test_kyberSwap_revertsWhen_tokenInIsTokenOut() public {
        token0.mint(address(router), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token0), 0, _mockSwap(10e18, 4e18, address(router)));

        vm.expectCall(address(kyber), "", 0);
        vm.expectRevert(AggregatorLib.AggregatorLibSameToken.selector);
        vm.prank(trader);
        router.execute(KYBER, inputs);
    }

    function test_kyberSwap_revertsWhen_unwired() public {
        UniPoolRouter bare = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(0), address(0)
        );
        assertEq(bare.getKyber(), address(0), "kyber starts unwired");
        token0.mint(address(bare), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(10e18, 4e18, trader));

        vm.expectCall(address(kyber), "", 0);
        vm.expectRevert(IUniPoolRouter.RouterKyberNotWired.selector);
        vm.prank(trader);
        bare.execute(KYBER, inputs);
    }

    function test_kyberSwap_unwiredAfterAnEnsoLeg_revertsNotWiredAndRollsTheEnsoLegBack() public {
        UniPoolRouter bare = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(0), address(0)
        );
        token0.mint(address(bare), 10e18);
        token1.mint(address(enso), 4e18);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(10e18, 4e18, address(bare)));
        inputs[1] = _input(address(token1), address(token0), 0, "");

        vm.expectRevert(IUniPoolRouter.RouterKyberNotWired.selector);
        vm.prank(trader);
        bare.execute(abi.encodePacked(ENSO, KYBER), inputs);

        assertEq(token0.balanceOf(address(bare)), 10e18, "the enso leg's pull was rolled back");
        assertEq(token1.balanceOf(address(enso)), 4e18, "the enso leg's output was rolled back");
    }

    function test_kyberSwap_callsOnlyTheRouterTheOwnerWiredLast() public {
        MockAggregator former = kyber;
        MockAggregator next = new MockAggregator();
        router.setKyber(address(next));
        token0.mint(address(router), 10e18);
        token1.mint(address(former), 4e18);
        token1.mint(address(next), 4e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(10e18, 4e18, trader));

        vm.expectCall(address(former), "", 0);
        vm.prank(trader);
        router.execute(KYBER, inputs);

        assertEq(token0.balanceOf(address(next)), 10e18, "the newly wired router ran the leg");
        assertEq(token1.balanceOf(address(former)), 4e18, "the former router was never reached");
    }

    function test_kyberSwap_theAggregatorTargetIsNeverAPerCallParameter() public {
        MockAggregator nordstern = new MockAggregator();
        router.setNordstern(address(nordstern));
        token0.mint(address(router), 30e18);
        token1.mint(address(enso), 4e18);
        token1.mint(address(nordstern), 4e18);
        token1.mint(address(kyber), 4e18);
        bytes memory data = _mockSwap(10e18, 4e18, address(router));
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _input(address(token0), address(token1), 0, data);
        inputs[1] = _input(address(token0), address(token1), 0, data);
        inputs[2] = _input(address(token0), address(token1), 0, data);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(address(this), address(token0), address(token1), address(enso), 10e18, 4e18);
        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(
            address(this), address(token0), address(token1), address(nordstern), 10e18, 4e18
        );
        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(address(this), address(token0), address(token1), address(kyber), 10e18, 4e18);
        router.execute(abi.encodePacked(ENSO, NORDSTERN, KYBER), inputs);

        assertEq(token0.balanceOf(address(enso)), 10e18, "enso pulled exactly its own leg");
        assertEq(token0.balanceOf(address(nordstern)), 10e18, "nordstern pulled exactly its own leg");
        assertEq(token0.balanceOf(address(kyber)), 10e18, "kyber pulled exactly its own leg");
        assertEq(token1.balanceOf(address(router)), 12e18, "every payout landed on the router");
    }

    function test_kyberSwap_nativeIn_forwardsValueWithNoApproval() public {
        vm.deal(trader, 5e18);
        token1.mint(address(kyber), 4e18);
        bytes memory data = abi.encodeCall(MockAggregator.mockSwapNativeIn, (address(token1), 4e18, address(router)));
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(NATIVE, address(token1), 5e18, data);
        inputs[1] = abi.encode(address(token1), MSG_SENDER, uint256(4e18), uint256(0));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, NATIVE, address(token1), address(kyber), 5e18, 4e18);
        vm.prank(trader);
        router.execute{ value: 5e18 }(abi.encodePacked(KYBER, SWEEP), inputs);

        assertEq(address(kyber).balance, 5e18, "kyber received the native value");
        assertEq(token1.balanceOf(trader), 4e18, "the user received the output");
        assertEq(address(router).balance, 0, "no native value left on the router");
    }

    function test_kyberSwap_nativeOutToTheUser_measuresNoOutput() public {
        vm.deal(address(kyber), 1 ether);
        token0.mint(address(router), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            _input(address(token0), NATIVE, 0, abi.encodeCall(MockAggregator.mockSwapNativeOut, (trader, 1 ether)));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), NATIVE, address(kyber), 0, 0);
        vm.prank(trader);
        router.execute(KYBER, inputs);

        assertEq(trader.balance, 1 ether, "the user received the native output");
        assertEq(address(router).balance, 0, "no native value left on the router");
    }

    function test_kyberSwap_nativeOutToTheRouterReverts() public {
        vm.deal(address(kyber), 1 ether);
        token0.mint(address(router), 10e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(
            address(token0), NATIVE, 0, abi.encodeCall(MockAggregator.mockSwapNativeOut, (address(router), 1 ether))
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorLib.AggregatorLibSwapFailed.selector,
                abi.encodeWithSelector(IUniPoolRouter.RouterInvalidEthSender.selector)
            )
        );
        router.execute(KYBER, inputs);
    }

    function test_kyberSwap_aMaliciousRouteCannotReenterTheRouterNorSpendAnotherBalance() public {
        address attacker = makeAddr("attacker");
        MaliciousAggregator malicious = new MaliciousAggregator();
        router.setKyber(address(malicious));
        malicious.arm(address(router), address(token1), attacker);
        token0.mint(address(router), 10e18);
        token1.mint(address(router), 20e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token1), 0, abi.encodeCall(MaliciousAggregator.attack, ()));

        vm.prank(trader);
        router.execute(KYBER, inputs);

        assertEq(malicious.executeError(), Lock.ContractLocked.selector, "reentrant execute was refused");
        assertEq(
            malicious.flashCallbackError(),
            IUniPoolRouter.RouterUnexpectedFlashCallback.selector,
            "the uninvited flash callback was refused"
        );
        assertFalse(malicious.stoleOtherBalance(), "no unrelated balance was ever spent");
        assertEq(token1.balanceOf(attacker), 0, "the attacker received no token1");
        assertEq(token0.balanceOf(address(router)), 10e18, "the router's token0 is untouched");
        assertEq(token1.balanceOf(address(router)), 20e18, "the router's token1 is untouched");
        assertEq(token0.allowance(address(router), address(malicious)), 0, "the swap's own approval was reset");
    }

    function _mockSwap(uint256 amountIn, uint256 amountOut, address recipient)
        internal
        view
        returns (bytes memory data_)
    {
        data_ = abi.encodeCall(
            MockAggregator.mockSwap, (address(token0), amountIn, address(token1), amountOut, recipient)
        );
    }

    function _input(address tokenIn, address tokenOut, uint256 ethValue, bytes memory data)
        internal
        pure
        returns (bytes memory input_)
    {
        input_ = abi.encode(tokenIn, tokenOut, ethValue, data);
    }
}
