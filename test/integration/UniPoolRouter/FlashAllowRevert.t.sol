// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { MockMorpho } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract FlashAllowRevertTest is UniPoolRouterFixture {
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant FLASH_TOLERATED =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)) | Commands.FLAG_ALLOW_REVERT);
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant UNDEFINED = abi.encodePacked(bytes1(0x29));

    uint256 internal constant AMOUNT = 20_000e18;
    uint256 internal constant LATER_AMOUNT = 7000e18;
    uint256 internal constant PULLED = 1234e18;
    uint256 internal constant HELD = 55e18;

    MockMorpho internal morpho;
    address internal recipient = makeAddr("recipient");
    address internal stranger = makeAddr("stranger");

    uint256 internal pairBefore;
    uint256 internal pairBCBefore;
    uint256 internal traderBefore;

    function setUp() public override {
        super.setUp();
        morpho = new MockMorpho();
        router.setMorpho(address(morpho));
        token1.mint(address(morpho), 1_000_000e18);
        token1.mint(trader, 500_000e18);
        vm.prank(trader);
        token1.approve(address(permit2), type(uint256).max);
        token0.mint(address(router), HELD);
        pairBefore = token1.balanceOf(address(pair));
        pairBCBefore = token1.balanceOf(address(pairBC));
        traderBefore = token1.balanceOf(trader);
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

    function _pull() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(PULLED));
    }

    function _sweepThatFails() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(tokenC), recipient, uint256(1), uint256(0));
    }

    function _sweepOfTheHeldToken0() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(token0), recipient, HELD, uint256(0));
    }

    function _pullThenFail() internal view returns (bytes memory input_) {
        input_ = _flash(address(pair), AMOUNT, abi.encodePacked(PULL, SWEEP), _two(_pull(), _sweepThatFails()));
    }

    function _assertNothingMoved() internal view {
        assertEq(token1.balanceOf(address(pair)), pairBefore, "the pair is whole");
        assertEq(token1.balanceOf(address(pairBC)), pairBCBefore, "the second pair is whole");
        assertEq(token1.balanceOf(trader), traderBefore, "the initiator paid nothing");
        assertEq(token1.balanceOf(address(router)), 0, "the router holds none of the flashed token");
        assertEq(token1.allowance(address(router), address(pair)), 0, "no allowance stands to the pair");
        assertEq(token1.allowance(address(router), address(morpho)), 0, "no allowance stands to morpho");
    }

    function test_flash_flaggedAndSucceeding_settlesAndLogsAsThePlainCommandDoes() public {
        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(trader, address(pair), address(token1), AMOUNT);
        vm.prank(trader);
        router.execute(FLASH_TOLERATED, _one(_flash(address(pair), AMOUNT, PULL, _one(_pull()))));

        assertEq(token1.balanceOf(address(pair)), pairBefore, "the pair is whole again");
        assertEq(token1.balanceOf(address(router)), PULLED, "the sub-batch's leftover stays for the batch to sweep");
        assertEq(traderBefore - token1.balanceOf(trader), PULLED, "the sub-batch pulled from the initiator");
        assertEq(token1.allowance(address(router), address(pair)), 0, "the pull consumed the whole approval");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_flash_flaggedAndFailing_isSkippedWhole_andTheNextCommandRuns() public {
        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH_TOLERATED, SWEEP), _two(_pullThenFail(), _sweepOfTheHeldToken0()));

        _assertNothingMoved();
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped flash ran");
    }

    function test_flash_unflaggedAndFailing_abortsTheBatchWithTheSubBatchsError() public {
        vm.prank(trader);
        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        router.execute(abi.encodePacked(FLASH, SWEEP), _two(_pullThenFail(), _sweepOfTheHeldToken0()));
    }

    function test_flash_flaggedAndFailing_aLaterFlashOfTheSameSourceStillSettles() public {
        bytes[] memory inputs = _two(_pullThenFail(), _flash(address(pair), LATER_AMOUNT, PULL, _one(_pull())));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(trader, address(pair), address(token1), LATER_AMOUNT);
        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH_TOLERATED, FLASH), inputs);

        assertEq(token1.balanceOf(address(pair)), pairBefore, "the pair is whole again");
        assertEq(token1.balanceOf(address(router)), PULLED, "only the settled flash's sub-batch left its pull");
        assertEq(traderBefore - token1.balanceOf(trader), PULLED, "the skipped flash's pull was rolled back");
        assertEq(token1.allowance(address(router), address(pair)), 0, "the pull consumed the whole approval");
    }

    /// forge-config: default.isolate = false
    function test_flash_flaggedAndFailing_leavesNoMarkerItsSourceCouldCallBackOn() public {
        vm.prank(trader);
        router.execute(FLASH_TOLERATED, _one(_pullThenFail()));

        bytes memory data = abi.encode(address(token1), AMOUNT, bytes(""), new bytes[](0));
        vm.prank(address(pair));
        vm.expectRevert(IUniPoolRouter.RouterUnexpectedFlashCallback.selector);
        IUniPoolRouter(address(router)).onUniPoolFlashLoan(address(token1), AMOUNT, 0, data);
    }

    function test_flash_flaggedAndFailingBecauseItsSubBatchSpentTheLoan_isSkippedAndThePairIsWhole() public {
        bytes memory spend = abi.encode(address(token1), recipient, uint256(0), uint256(0));

        vm.prank(trader);
        router.execute(
            abi.encodePacked(FLASH_TOLERATED, SWEEP),
            _two(_flash(address(pair), AMOUNT, SWEEP, _one(spend)), _sweepOfTheHeldToken0())
        );

        _assertNothingMoved();
        assertEq(token1.balanceOf(recipient), 0, "the loan did not leave with the sweep");
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped flash ran");
    }

    function test_flash_flaggedMorphoSourceFailing_isSkippedAndMorphoIsWhole() public {
        uint256 morphoBefore = token1.balanceOf(address(morpho));
        bytes memory failing = _flash(address(morpho), AMOUNT, SWEEP, _one(_sweepThatFails()));

        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH_TOLERATED, SWEEP), _two(failing, _sweepOfTheHeldToken0()));

        _assertNothingMoved();
        assertEq(token1.balanceOf(address(morpho)), morphoBefore, "morpho is whole");
        assertEq(morpho.calls(), 0, "the source's own frame rolled back");
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped flash ran");
    }

    function test_flash_flaggedWithASourceThatIsNoPair_isSkipped() public {
        bytes memory refused = _flash(stranger, AMOUNT, "", new bytes[](0));

        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH_TOLERATED, SWEEP), _two(refused, _sweepOfTheHeldToken0()));

        _assertNothingMoved();
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped flash ran");
    }

    function test_flash_flaggedWithAnUndefinedOpcodeInItsSubBatch_abortsTheBatch() public {
        bytes memory typo = _flash(address(pair), AMOUNT, UNDEFINED, _one(""));

        vm.prank(trader);
        vm.expectPartialRevert(IUniPoolRouter.InvalidCommandType.selector);
        router.execute(abi.encodePacked(FLASH_TOLERATED, SWEEP), _two(typo, _sweepOfTheHeldToken0()));
    }

    function test_flash_unflaggedWithAnUndefinedOpcodeInItsSubBatch_revertsNamingThatOpcode() public {
        bytes memory typo = _flash(address(pair), AMOUNT, UNDEFINED, _one(""));

        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, uint256(0x29)));
        router.execute(FLASH, _one(typo));
    }

    function test_flash_aFlaggedFlashFailingInsideAPlainFlash_isSkippedAndTheOuterFlashSettles() public {
        bytes memory inner =
            _flash(address(pairBC), AMOUNT, abi.encodePacked(PULL, SWEEP), _two(_pull(), _sweepThatFails()));
        bytes memory outer =
            _flash(address(pair), AMOUNT, abi.encodePacked(FLASH_TOLERATED, PULL), _two(inner, _pull()));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(trader, address(pair), address(token1), AMOUNT);
        vm.prank(trader);
        router.execute(FLASH, _one(outer));

        assertEq(token1.balanceOf(address(pair)), pairBefore, "the outer source is whole");
        assertEq(token1.balanceOf(address(pairBC)), pairBCBefore, "the inner source is whole");
        assertEq(token1.balanceOf(address(router)), PULLED, "only the outer sub-batch's own pull stays");
        assertEq(traderBefore - token1.balanceOf(trader), PULLED, "the inner flash's pull was rolled back");
        assertEq(token1.allowance(address(router), address(pairBC)), 0, "no allowance stands to the inner source");
    }

    function test_flash_aPlainFlashFailingInsideAFlaggedFlash_skipsTheOuterFlashWhole() public {
        bytes memory inner = _flash(address(pairBC), AMOUNT, SWEEP, _one(_sweepThatFails()));
        bytes memory outer = _flash(address(pair), AMOUNT, abi.encodePacked(PULL, FLASH), _two(_pull(), inner));

        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH_TOLERATED, SWEEP), _two(outer, _sweepOfTheHeldToken0()));

        _assertNothingMoved();
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped flash ran");
    }
}
