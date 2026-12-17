// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { MockMorpho } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract FlashAllowRevertLogsTest is UniPoolRouterFixture {
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant FLASH_TOLERATED =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)) | Commands.FLAG_ALLOW_REVERT);
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));

    uint256 internal constant AMOUNT = 20_000e18;
    uint256 internal constant LATER_AMOUNT = 7000e18;
    uint256 internal constant PULLED = 1234e18;
    uint256 internal constant HELD = 55e18;

    MockMorpho internal morpho;
    address internal recipient = makeAddr("recipient");

    struct Run {
        Vm.Log[] logs;
        bool[] toleratedFramesReverted;
    }

    function setUp() public override {
        super.setUp();
        morpho = new MockMorpho();
        router.setMorpho(address(morpho));
        token1.mint(address(morpho), 1_000_000e18);
        token1.mint(trader, 500_000e18);
        vm.prank(trader);
        token1.approve(address(permit2), type(uint256).max);
        token0.mint(address(router), HELD);
    }

    function test_flash_flaggedAndFailing_emitsItsFlashTakenOnlyInsideTheFrameThatRevertsWhole() public {
        Run memory run =
            _run(abi.encodePacked(FLASH_TOLERATED, SWEEP), _two(_pullThenFail(address(pair)), _sweepHeld()));

        assertEq(_flashTakenCount(run.logs, address(pair), AMOUNT), 1, "the flagged flash emitted its FlashTaken");
        _assertToleratedFramesReverted(run, 1);
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped flash ran");
    }

    function test_flash_flaggedMorphoSourceFailing_emitsItsFlashTakenOnlyInsideTheFrameThatRevertsWhole() public {
        bytes memory failing = _flash(address(morpho), AMOUNT, SWEEP, _one(_sweepThatFails()));

        Run memory run = _run(abi.encodePacked(FLASH_TOLERATED, SWEEP), _two(failing, _sweepHeld()));

        assertEq(_flashTakenCount(run.logs, address(morpho), AMOUNT), 1, "the flagged flash emitted its FlashTaken");
        _assertToleratedFramesReverted(run, 1);
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped flash ran");
    }

    function test_flash_flaggedAndFailing_thenASettlingFlash_onlyTheSettlingFlashsLogStandsOutsideARevertedFrame()
        public
    {
        bytes[] memory inputs =
            _two(_pullThenFail(address(pair)), _flash(address(pair), LATER_AMOUNT, PULL, _one(_pull())));

        Run memory run = _run(abi.encodePacked(FLASH_TOLERATED, FLASH), inputs);

        assertEq(_flashTakenCount(run.logs, address(pair), AMOUNT), 1, "the flagged flash emitted its FlashTaken");
        assertEq(_flashTakenCount(run.logs, address(pair), LATER_AMOUNT), 1, "the settling flash logged once");
        _assertToleratedFramesReverted(run, 1);
    }

    function test_flash_aFlaggedFlashFailingInsideAPlainFlash_onlyTheInnerFlashsFrameReverts() public {
        bytes memory inner = _pullThenFail(address(pairBC));
        bytes memory outer =
            _flash(address(pair), AMOUNT, abi.encodePacked(FLASH_TOLERATED, PULL), _two(inner, _pull()));

        Run memory run = _run(FLASH, _one(outer));

        assertEq(_flashTakenCount(run.logs, address(pair), AMOUNT), 1, "the outer flash logged once");
        assertEq(_flashTakenCount(run.logs, address(pairBC), AMOUNT), 1, "the inner flagged flash emitted its log");
        _assertToleratedFramesReverted(run, 1);
        assertEq(token1.balanceOf(address(router)), PULLED, "only the outer sub-batch's own pull stays");
    }

    function _run(bytes memory commands, bytes[] memory inputs) internal returns (Run memory run_) {
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(trader);
        router.execute(commands, inputs);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        run_.logs = vm.getRecordedLogs();
        run_.toleratedFramesReverted = _toleratedFramesReverted(accesses);
    }

    function _assertToleratedFramesReverted(Run memory run, uint256 frames) internal pure {
        assertEq(run.toleratedFramesReverted.length, frames, "one tolerated frame per flagged command");
        for (uint256 i; i < frames; ++i) {
            assertTrue(run.toleratedFramesReverted[i], "the tolerated frame holding the flash reverted whole");
        }
    }

    function _toleratedFramesReverted(Vm.AccountAccess[] memory accesses)
        internal
        view
        returns (bool[] memory reverted_)
    {
        uint256 count;
        for (uint256 i; i < accesses.length; ++i) {
            if (_isToleratedFrame(accesses[i])) ++count;
        }
        reverted_ = new bool[](count);
        count = 0;
        for (uint256 i; i < accesses.length; ++i) {
            if (_isToleratedFrame(accesses[i])) reverted_[count++] = accesses[i].reverted;
        }
    }

    function _isToleratedFrame(Vm.AccountAccess memory access) internal view returns (bool isToleratedFrame_) {
        isToleratedFrame_ = access.kind == VmSafe.AccountAccessKind.Call && access.account == address(router)
            && access.accessor == address(router) && access.data.length >= 4
            && bytes4(access.data) == IUniPoolRouter.dispatch.selector;
    }

    function _flashTakenCount(Vm.Log[] memory logs, address source, uint256 amount)
        internal
        view
        returns (uint256 count_)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(router) && logs[i].topics.length == 4
                    && logs[i].topics[0] == IUniPoolRouter.FlashTaken.selector
                    && logs[i].topics[1] == bytes32(uint256(uint160(trader)))
                    && logs[i].topics[2] == bytes32(uint256(uint160(source)))
                    && logs[i].topics[3] == bytes32(uint256(uint160(address(token1))))
                    && abi.decode(logs[i].data, (uint256)) == amount
            ) ++count_;
        }
    }

    function _one(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _two(bytes memory first, bytes memory second) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](2);
        (inputs_[0], inputs_[1]) = (first, second);
    }

    function _flash(address source, uint256 amount, bytes memory subCommands, bytes[] memory subInputs)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(source, address(token1), amount, subCommands, subInputs);
    }

    function _pullThenFail(address source) internal view returns (bytes memory input_) {
        input_ = _flash(source, AMOUNT, abi.encodePacked(PULL, SWEEP), _two(_pull(), _sweepThatFails()));
    }

    function _pull() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(PULLED));
    }

    function _sweepThatFails() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(tokenC), recipient, uint256(1), uint256(0));
    }

    function _sweepHeld() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(token0), recipient, HELD, uint256(0));
    }
}
