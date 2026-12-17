// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { AggregatorLib } from "../../../src/UniPoolRouter/libraries/AggregatorLib.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { MockAggregator } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract AggregatorLegRefusalsTest is UniPoolRouterFixture {
    bytes1 internal constant ENSO = bytes1(uint8(Commands.ENSO_SWAP));
    bytes1 internal constant NORDSTERN = bytes1(uint8(Commands.NORDSTERN_SWAP));
    bytes1 internal constant FLASH = bytes1(uint8(Commands.UNIPOOL_FLASH));
    address internal constant NATIVE = AggregatorLib.NATIVE_ASSET;

    uint256 internal constant HELD = 10e18;
    uint256 internal constant OUT = 4e18;
    uint256 internal constant AMOUNT = 20_000e18;

    function setUp() public override {
        super.setUp();
        token0.mint(address(router), HELD);
        token0.mint(address(enso), HELD);
        token1.mint(address(enso), OUT);
    }

    function test_ensoSwap_tokenInIsTokenOut_revertsSameToken() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(address(token0), address(token0), 0, _mockSwap(address(token0), address(token0)));

        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.approve.selector), 0);
        vm.expectCall(address(enso), "", 0);
        vm.expectRevert(AggregatorLib.AggregatorLibSameToken.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(ENSO), inputs);
    }

    function test_aggregatorSwap_nativeInIsNativeOut_revertsSameTokenOnEitherVenue() public {
        address nordstern = address(new MockAggregator());
        router.setNordstern(nordstern);
        bytes1[2] memory venues = [ENSO, NORDSTERN];
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(NATIVE, NATIVE, 1 ether, abi.encodeCall(MockAggregator.noopSwap, ()));
        vm.deal(trader, 1 ether);

        vm.expectCall(address(enso), "", 0);
        vm.expectCall(nordstern, "", 0);
        for (uint256 i; i < venues.length; ++i) {
            vm.expectRevert(AggregatorLib.AggregatorLibSameToken.selector);
            vm.prank(trader);
            router.execute{ value: 1 ether }(abi.encodePacked(venues[i]), inputs);
        }
    }

    function test_nordsternSwap_unwiredAfterAnEnsoLeg_revertsNotWiredAndRollsTheEnsoLegBack() public {
        assertEq(router.getNordstern(), address(0), "the fixture's router leaves nordstern unwired");
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(address(token0), address(token1), 0, _mockSwap(address(token0), address(token1)));
        inputs[1] = _input(address(token1), address(token0), 0, "");

        vm.expectCall(address(token1), abi.encodeWithSelector(IERC20.approve.selector), 0);
        vm.expectRevert(IUniPoolRouter.RouterNordsternNotWired.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(ENSO, NORDSTERN), inputs);
    }

    function test_nordsternSwap_unwiredInsideAFlashSubBatch_revertsNotWired() public {
        bytes[] memory subInputs = new bytes[](1);
        subInputs[0] = _input(address(token1), address(token0), 0, "");
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), address(token1), AMOUNT, abi.encodePacked(NORDSTERN), subInputs);

        vm.expectCall(address(token1), abi.encodeWithSelector(IERC20.approve.selector), 0);
        vm.expectRevert(IUniPoolRouter.RouterNordsternNotWired.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH), inputs);
    }

    function _mockSwap(address tokenIn, address tokenOut) internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(
            MockAggregator.mockSwap, (tokenIn, HELD, tokenOut, tokenIn == tokenOut ? HELD : OUT, address(router))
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
