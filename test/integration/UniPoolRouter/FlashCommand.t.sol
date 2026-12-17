// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { stdError } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { IUniPoolFactory } from "../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { MockFlashSource, MockMorpho } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract FlashCallbackProbe {
    Vm internal constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address public target;
    address public caller;
    address public token;
    uint256 public amount;
    bytes4 public lastError;
    bool public ran;

    function arm(address target_, address caller_, address token_, uint256 amount_) external {
        target = target_;
        caller = caller_;
        token = token_;
        amount = amount_;
        ran = false;
        lastError = bytes4(0);
    }

    fallback() external payable {
        ran = true;
        VM.prank(caller);
        try IUniPoolFlashBorrower(target).onUniPoolFlashLoan(token, amount, 0, "") {
            lastError = bytes4(0);
        } catch (bytes memory err) {
            lastError = bytes4(err);
        }
    }
}

contract UniPoolRouterFlashCommandTest is UniPoolRouterFixture {
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant ENSO = abi.encodePacked(bytes1(uint8(Commands.ENSO_SWAP)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));

    uint256 internal constant AMOUNT = 20_000e18;
    uint256 internal constant SOURCE_FEE = 37e18;

    MockMorpho internal morpho;
    MockFlashSource internal feeSource;
    FlashCallbackProbe internal probe;

    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        morpho = new MockMorpho();
        router.setMorpho(address(morpho));
        token1.mint(address(morpho), 1_000_000e18);

        feeSource = new MockFlashSource(IERC20(address(token0)), IERC20(address(tokenC)), SOURCE_FEE);
        token0.mint(address(feeSource), 500_000e18);

        probe = new FlashCallbackProbe();
        token1.mint(trader, 500_000e18);
        vm.startPrank(trader);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_flash_pairSourceRoundTripsAnEmptySubBatch() public {
        uint256 pairBefore = token1.balanceOf(address(pair));

        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, "", new bytes[](0)));

        assertEq(token1.balanceOf(address(pair)), pairBefore, "the pair is whole again");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        assertEq(token1.allowance(address(router), address(pair)), 0, "the pull consumed the whole approval");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_flash_morphoSourceRoundTripsAnEmptySubBatch() public {
        uint256 morphoBefore = token1.balanceOf(address(morpho));

        router.execute(FLASH, _inputs(address(morpho), address(token1), AMOUNT, "", new bytes[](0)));

        assertEq(token1.balanceOf(address(morpho)), morphoBefore, "morpho is whole again");
        assertEq(morpho.calls(), 1, "the source was called exactly once");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        assertEq(token1.allowance(address(router), address(morpho)), 0, "the pull consumed the whole approval");
    }

    function test_flash_morphoReportingAnAmountOtherThanTheOneAskedForReverts() public {
        uint256 morphoBefore = token1.balanceOf(address(morpho));

        morpho.setLentAssets(AMOUNT + 1);
        vm.expectRevert(IUniPoolRouter.RouterFlashAmountMismatch.selector);
        router.execute(FLASH, _inputs(address(morpho), address(token1), AMOUNT, "", new bytes[](0)));

        morpho.setLentAssets(AMOUNT - 1);
        vm.expectRevert(IUniPoolRouter.RouterFlashAmountMismatch.selector);
        router.execute(FLASH, _inputs(address(morpho), address(token1), AMOUNT, "", new bytes[](0)));

        assertEq(token1.balanceOf(address(morpho)), morphoBefore, "morpho is whole");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        assertEq(token1.allowance(address(router), address(morpho)), 0, "no allowance stands");
    }

    function test_flash_anUnknownSourceRevertsBeforeItIsCalled() public {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterInvalidFlashSource.selector, stranger));
        router.execute(FLASH, _inputs(stranger, address(token1), AMOUNT, "", new bytes[](0)));

        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterInvalidFlashSource.selector, address(feeSource)));
        router.execute(FLASH, _inputs(address(feeSource), address(token0), AMOUNT, "", new bytes[](0)));

        assertEq(feeSource.calls(), 0, "the source was never asked to lend");
        assertEq(token0.balanceOf(address(router)), 0, "nothing moved");
    }

    function test_flash_theZeroAddressIsNeverASourceWiredOrNot() public {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterInvalidFlashSource.selector, address(0)));
        router.execute(FLASH, _inputs(address(0), address(token1), AMOUNT, "", new bytes[](0)));

        UniPoolRouter bare = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(0), address(0)
        );
        assertEq(address(bare.getMorpho()), address(0), "no morpho is wired");

        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterInvalidFlashSource.selector, address(0)));
        bare.execute(FLASH, _inputs(address(0), address(token1), AMOUNT, "", new bytes[](0)));
    }

    function test_flash_aTokenTheSourceDoesNotHoldSurfacesThePairsOwnError() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashInvalidToken.selector);
        router.execute(FLASH, _inputs(address(pair), address(tokenC), AMOUNT, "", new bytes[](0)));
    }

    function test_onUniPoolFlashLoan_aStrangerIsRejected() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolRouter.RouterUnexpectedFlashCallback.selector);
        IUniPoolRouter(address(router)).onUniPoolFlashLoan(address(token1), AMOUNT, 0, "");

        vm.prank(address(pair));
        vm.expectRevert(IUniPoolRouter.RouterUnexpectedFlashCallback.selector);
        IUniPoolRouter(address(router)).onUniPoolFlashLoan(address(token1), AMOUNT, 0, "");
    }

    function test_onMorphoFlashLoan_aStrangerIsRejected() public {
        bytes memory data = abi.encode(address(token1), AMOUNT, bytes(""), new bytes[](0));

        vm.prank(stranger);
        vm.expectRevert(IUniPoolRouter.RouterUnexpectedFlashCallback.selector);
        IUniPoolRouter(address(router)).onMorphoFlashLoan(AMOUNT, data);

        vm.prank(address(morpho));
        vm.expectRevert(IUniPoolRouter.RouterUnexpectedFlashCallback.selector);
        IUniPoolRouter(address(router)).onMorphoFlashLoan(AMOUNT, data);
    }

    function test_onUniPoolFlashLoan_anotherFactoryPairCannotHijackALiveFlash() public {
        probe.arm(address(router), address(pairBC), address(token1), AMOUNT);
        router.setEnso(address(probe));
        uint256 pairBefore = token1.balanceOf(address(pair));

        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, ENSO, _probeCall()));

        assertTrue(probe.ran(), "the probe ran inside the sub-batch");
        assertEq(
            probe.lastError(),
            IUniPoolRouter.RouterUnexpectedFlashCallback.selector,
            "a real pair with attacker data is rejected"
        );
        assertEq(token1.balanceOf(address(pair)), pairBefore, "the flash still settled");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
    }

    function test_onUniPoolFlashLoan_theLiveSourceCannotCallBackTwice() public {
        probe.arm(address(router), address(pair), address(token1), AMOUNT);
        router.setEnso(address(probe));

        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, ENSO, _probeCall()));

        assertTrue(probe.ran(), "the probe ran inside the sub-batch");
        assertEq(
            probe.lastError(), IUniPoolRouter.RouterUnexpectedFlashCallback.selector, "the marker was consumed at entry"
        );
    }

    function test_flash_approvesTheSourceExactlyItsPrincipalPlusFee() public {
        _whitelistFeeSource();
        uint256 sourceBefore = token0.balanceOf(address(feeSource));
        token0.mint(address(router), SOURCE_FEE);

        router.execute(FLASH, _inputs(address(feeSource), address(token0), AMOUNT, "", new bytes[](0)));

        assertEq(feeSource.allowanceAtPull(), AMOUNT + SOURCE_FEE, "approved the principal and the fee, no more");
        assertEq(token0.balanceOf(address(feeSource)), sourceBefore + SOURCE_FEE, "the source kept its fee");
        assertEq(token0.allowance(address(router), address(feeSource)), 0, "the pull consumed the whole approval");
        assertEq(token0.balanceOf(address(router)), 0, "nothing stays on the router");
    }

    function test_flash_approvesOnlyThePrincipalOnAZeroFeeSource() public {
        _whitelistFeeSource();
        feeSource.setFee(0);

        router.execute(FLASH, _inputs(address(feeSource), address(token0), AMOUNT, "", new bytes[](0)));

        assertEq(feeSource.allowanceAtPull(), AMOUNT, "approved exactly the principal");
    }

    function test_flash_nestsThreeDistinctSourcesInOneTransaction() public {
        uint256 pairBefore = token1.balanceOf(address(pair));
        uint256 pairBCBefore = token1.balanceOf(address(pairBC));
        uint256 morphoBefore = token1.balanceOf(address(morpho));

        bytes[] memory innerWork = new bytes[](1);
        innerWork[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint256(10_000e18), uint256(0));

        bytes memory level3 = abi.encode(address(morpho), address(token1), uint256(6000e18), SWEEP, innerWork);
        bytes memory level2 = abi.encode(address(pairBC), address(token1), uint256(2000e18), FLASH, _wrap(level3));
        bytes memory level1 = abi.encode(address(pair), address(token1), uint256(2000e18), FLASH, _wrap(level2));

        router.execute(FLASH, _wrap(level1));

        assertEq(token1.balanceOf(address(pair)), pairBefore, "the first source is whole again");
        assertEq(token1.balanceOf(address(pairBC)), pairBCBefore, "the second source is whole again");
        assertEq(token1.balanceOf(address(morpho)), morphoBefore, "the third source is whole again");
        assertEq(morpho.calls(), 1, "the innermost source was entered once");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
        _assertPairNotShort(pairBC, token1, true, "pairBC token1");
    }

    function test_flash_nestedOnTheSameSourceRevertsInTheCore() public {
        bytes memory inner = abi.encode(address(pair), address(token1), AMOUNT, "", new bytes[](0));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairFlashNested.selector);
        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, FLASH, _wrap(inner)));
    }

    function test_flash_aRetiredGenerationIsASourceAndIsRepaid() public {
        IUniPoolPair retired = IUniPoolPair(address(pair));
        IUniPoolPair latest = _createNextGeneration();
        assertEq(factory.getPairsOf(address(token0), address(token1))[1], address(latest), "the couple has two");
        uint256 retiredBefore = token1.balanceOf(address(retired));

        router.execute(FLASH, _inputs(address(retired), address(token1), AMOUNT, "", new bytes[](0)));

        assertEq(token1.balanceOf(address(retired)), retiredBefore, "the retired generation is whole again");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        assertEq(token1.allowance(address(router), address(retired)), 0, "the pull consumed the whole approval");
        _assertPairNotShort(retired, token1, false, "retired token1");
    }

    function test_flash_nestsTheLatestAndTheRetiredGenerationOfOneCouple() public {
        IUniPoolPair retired = IUniPoolPair(address(pair));
        IUniPoolPair latest = _createNextGeneration();
        uint256 retiredBefore = token1.balanceOf(address(retired));
        uint256 latestBefore = token1.balanceOf(address(latest));

        bytes[] memory innerWork = new bytes[](1);
        innerWork[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, 2 * AMOUNT, uint256(0));
        bytes memory inner = abi.encode(address(retired), address(token1), AMOUNT, SWEEP, innerWork);

        router.execute(FLASH, _inputs(address(latest), address(token1), AMOUNT, FLASH, _wrap(inner)));

        assertEq(token1.balanceOf(address(latest)), latestBefore, "the latest generation is whole again");
        assertEq(token1.balanceOf(address(retired)), retiredBefore, "the retired generation is whole again");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        _assertPairNotShort(latest, token1, false, "latest token1");
        _assertPairNotShort(retired, token1, false, "retired token1");
    }

    function test_flash_sweepingTheFlashedTokenInTheSubBatchRevertsEverything() public {
        uint256 pairBefore = token1.balanceOf(address(pair));
        uint256 traderBefore = token1.balanceOf(trader);

        bytes[] memory sub = new bytes[](1);
        sub[0] = abi.encode(address(token1), trader, uint256(0), uint256(0));

        vm.expectRevert(stdError.arithmeticError);
        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, SWEEP, sub));

        assertEq(token1.balanceOf(address(pair)), pairBefore, "the pair is untouched");
        assertEq(token1.balanceOf(trader), traderBefore, "the sweeper got nothing");
        assertEq(token1.balanceOf(address(router)), 0, "the router is untouched");
    }

    function test_flash_leavesTheSubBatchLeftoverOnTheRouter() public {
        uint256 extra = 1234e18;
        bytes[] memory sub = new bytes[](1);
        sub[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(extra));

        vm.prank(trader);
        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, PULL, sub));

        assertEq(token1.balanceOf(address(router)), extra, "the flash refunds nothing of its own");
    }

    function test_flash_trailingSweepsHandTheLeftoverToTheInitiatorAndEmptyTheRouter() public {
        uint256 extra = 1234e18;
        uint256 traderBefore = token1.balanceOf(trader);

        bytes[] memory sub = new bytes[](1);
        sub[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(extra));

        bytes[] memory outer = new bytes[](2);
        outer[0] = abi.encode(address(pair), address(token1), AMOUNT, PULL, sub);
        outer[1] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));

        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH, SWEEP), outer);

        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty");
        assertEq(token1.balanceOf(trader), traderBefore, "the pull came back to the initiator");
    }

    function test_flash_anAttackerSweepingAfterASweptBatchGetsNothing() public {
        uint256 extra = 1234e18;
        bytes[] memory sub = new bytes[](1);
        sub[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(extra));

        bytes[] memory outer = new bytes[](2);
        outer[0] = abi.encode(address(pair), address(token1), AMOUNT, PULL, sub);
        outer[1] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));

        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH, SWEEP), outer);

        address attacker = makeAddr("attacker");
        bytes[] memory drain = new bytes[](2);
        drain[0] = abi.encode(address(token0), attacker, uint256(0), uint256(0));
        drain[1] = abi.encode(address(token1), attacker, uint256(0), uint256(0));

        vm.prank(attacker);
        router.execute(abi.encodePacked(SWEEP, SWEEP), drain);

        assertEq(token0.balanceOf(attacker), 0, "attacker swept no token0");
        assertEq(token1.balanceOf(attacker), 0, "attacker swept no token1");
    }

    function test_flash_aRevertingSubBatchBubblesVerbatim() public {
        bytes[] memory sub = new bytes[](1);
        sub[0] = abi.encode(address(token1), trader, uint256(type(uint256).max), uint256(0));

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, SWEEP, sub));
    }

    function test_flash_pairSourceEmitsFlashTakenForTheInitiator() public {
        bytes[] memory sub = new bytes[](1);
        sub[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(1e18));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(trader, address(pair), address(token1), AMOUNT);
        vm.prank(trader);
        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, PULL, sub));
    }

    function test_flash_morphoSourceEmitsFlashTaken() public {
        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.FlashTaken(trader, address(morpho), address(token1), AMOUNT);
        vm.prank(trader);
        router.execute(FLASH, _inputs(address(morpho), address(token1), AMOUNT, "", new bytes[](0)));
    }

    function test_flash_flashTakenPrecedesEveryLogOfItsSubBatch() public {
        bytes[] memory sub = new bytes[](1);
        sub[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(1e18));

        vm.recordLogs();
        vm.prank(trader);
        router.execute(FLASH, _inputs(address(pair), address(token1), AMOUNT, PULL, sub));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 flashAt = type(uint256).max;
        uint256 pullAt = type(uint256).max;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(router) && logs[i].topics[0] == IUniPoolRouter.FlashTaken.selector) {
                flashAt = i;
            }
            if (
                pullAt == type(uint256).max && logs[i].emitter == address(token1)
                    && logs[i].topics[0] == IERC20.Transfer.selector
                    && address(uint160(uint256(logs[i].topics[1]))) == trader
            ) pullAt = i;
        }
        assertLt(flashAt, logs.length, "the flash was logged");
        assertLt(pullAt, logs.length, "the sub-batch pulled from the initiator");
        assertLt(flashAt, pullAt, "the flash log comes before its sub-batch's");
    }

    function test_flash_nestedSourcesEmitOneFlashTakenPerLevelInEntryOrder() public {
        bytes[] memory innerWork = new bytes[](1);
        innerWork[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint256(10_000e18), uint256(0));

        bytes memory level3 = abi.encode(address(morpho), address(token1), uint256(6000e18), SWEEP, innerWork);
        bytes memory level2 = abi.encode(address(pairBC), address(token1), uint256(2000e18), FLASH, _wrap(level3));
        bytes memory level1 = abi.encode(address(pair), address(token1), uint256(2000e18), FLASH, _wrap(level2));

        vm.recordLogs();
        vm.prank(trader);
        router.execute(FLASH, _wrap(level1));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        address[3] memory sources = [address(pair), address(pairBC), address(morpho)];
        uint256[3] memory amounts = [uint256(2000e18), uint256(2000e18), uint256(6000e18)];
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(router) || logs[i].topics[0] != IUniPoolRouter.FlashTaken.selector) {
                continue;
            }
            assertLt(seen, 3, "no more than one log per level");
            assertEq(address(uint160(uint256(logs[i].topics[1]))), trader, "the initiator survives the self-call");
            assertEq(address(uint160(uint256(logs[i].topics[2]))), sources[seen], "the level's source");
            assertEq(address(uint160(uint256(logs[i].topics[3]))), address(token1), "the level's token");
            assertEq(abi.decode(logs[i].data, (uint256)), amounts[seen], "the level's amount");
            ++seen;
        }
        assertEq(seen, 3, "one log per level");
    }

    function test_flash_aRefusedSourceEmitsNothing() public {
        vm.recordLogs();
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterInvalidFlashSource.selector, stranger));
        router.execute(FLASH, _inputs(stranger, address(token1), AMOUNT, "", new bytes[](0)));
        _assertNoFlashTaken(vm.getRecordedLogs());
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_flash_roundTripsAnyAmountWithinMaxFlashLoan(uint256 amount) public {
        uint256 max = IUniPoolPair(address(pair)).maxFlashLoan(address(token1));
        amount = bound(amount, 1, max);

        router.execute(FLASH, _inputs(address(pair), address(token1), amount, "", new bytes[](0)));

        assertEq(token1.balanceOf(address(pair)), max, "the pair is whole again");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stays on the router");
        assertEq(token1.allowance(address(router), address(pair)), 0, "the pull consumed the whole approval");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function _assertNoFlashTaken(Vm.Log[] memory logs) internal pure {
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(
                logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolRouter.FlashTaken.selector, "no flash log"
            );
        }
    }

    function _createNextGeneration() internal returns (IUniPoolPair latest_) {
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        (latest_,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
    }

    function _whitelistFeeSource() internal {
        vm.mockCall(address(factory), abi.encodeCall(IUniPoolFactory.isPair, (address(feeSource))), abi.encode(true));
    }

    function _probeCall() internal view returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(address(token0), address(token1), uint256(0), abi.encodeWithSignature("ping()"));
    }

    function _wrap(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _inputs(address source, address token, uint256 amount, bytes memory subCommands, bytes[] memory subInputs)
        internal
        pure
        returns (bytes[] memory inputs_)
    {
        inputs_ = _wrap(abi.encode(source, token, amount, subCommands, subInputs));
    }
}
