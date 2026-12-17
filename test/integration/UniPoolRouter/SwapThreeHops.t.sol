// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { logsHash, netStorageWrites } from "../../utils/StateDiff.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract SwapThreeHopsTest is UniPoolRouterFixture {
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_OUT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));
    bytes internal constant SWAP_IN_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED)));
    bytes internal constant SWAP_OUT_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED)));

    bytes4 internal constant PLAIN_SWAP = bytes4(keccak256("swap((uint128,uint128,bool,address,bytes))"));

    uint128 internal constant AMOUNT_IN = 10_000e18;
    uint128 internal constant SMALL_IN = 1000e18;
    uint128 internal constant SURPLUS = 1000;
    uint256 internal constant STOCK = 1_000_000e18;
    uint256 internal constant HINT_FIELDS = 16;

    IUniPoolPair internal pairCA;
    address internal recipient = makeAddr("recipient");

    struct Shot {
        bool ok;
        bytes ret;
        uint256 out;
        bytes32 state;
        uint256 writes;
        bytes32 events;
    }

    function setUp() public override {
        super.setUp();
        token0.mint(owner, 2_000_000e18);
        tokenC.mint(owner, 1_000_000e18);
        (pairCA,) = createOpenPair(factory, address(token0), address(tokenC), 10_000, 2_000_000e18, 1_000_000e18, lp);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](3);
        (pairs[0], pairs[1], pairs[2]) = (IUniPoolPair(address(pair)), pairBC, pairCA);
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        token0.mint(trader, STOCK);
        token1.mint(trader, STOCK);
        tokenC.mint(trader, STOCK);
        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _triangle() internal view returns (address[] memory path_) {
        path_ = new address[](7);
        path_[0] = address(token0);
        path_[1] = address(pair);
        path_[2] = address(token1);
        path_[3] = address(pairBC);
        path_[4] = address(tokenC);
        path_[5] = address(pairCA);
        path_[6] = address(token0);
    }

    function _backAndForth(uint256 hops) internal view returns (address[] memory path_) {
        path_ = new address[](2 * hops + 1);
        for (uint256 i; i <= 2 * hops; ++i) {
            path_[i] = i % 2 == 1 ? address(pair) : (i % 4 == 0 ? address(token0) : address(token1));
        }
    }

    function _chain(uint128 amountIn) internal view returns (uint128 first_, uint128 second_, uint128 third_) {
        (first_,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);
        (second_,,,) = quoter.quoteAmountOut(address(pairBC), address(token1), first_);
        (third_,,,) = quoter.quoteAmountOut(address(pairCA), address(tokenC), second_);
    }

    function _input(uint256 amountIn, uint128 amountOut, address[] memory path, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(amountIn, amountOut, path, recipient, payment);
    }

    function _one(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _run(bytes memory command, bytes memory input) internal {
        vm.prank(trader);
        router.execute(command, _one(input));
    }

    function _assertTheRouterIsEmpty() internal view {
        assertEq(token0.balanceOf(address(router)), 0, "token0 stays on the router");
        assertEq(token1.balanceOf(address(router)), 0, "token1 stays on the router");
        assertEq(tokenC.balanceOf(address(router)), 0, "tokenC stays on the router");
    }

    function _shot(bytes memory command, bytes memory input, IERC20 tokenOut) internal returns (Shot memory s_) {
        uint256 before = tokenOut.balanceOf(recipient);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(trader);
        try router.execute(command, _one(input)) {
            s_.ok = true;
        } catch (bytes memory reason) {
            s_.ret = reason;
        }
        (s_.state, s_.writes) = netStorageWrites(vm.stopAndReturnStateDiff());
        s_.events = logsHash(vm.getRecordedLogs());
        s_.out = tokenOut.balanceOf(recipient) - before;
        _assertTheRouterIsEmpty();
    }

    function _assertHintedIsPlain(
        bytes memory plain,
        bytes memory hinted,
        bytes memory input,
        uint256 hints,
        IERC20 tokenOut,
        string memory what
    ) internal {
        uint256 snapshot = vm.snapshotState();
        Shot memory a = _shot(plain, input, tokenOut);
        vm.revertToState(snapshot);
        Shot memory b = _shot(hinted, abi.encodePacked(input, hints), tokenOut);
        vm.revertToState(snapshot);
        assertTrue(a.ok, string.concat(what, ": the plain command lands"));
        assertGt(a.out, 0, string.concat(what, ": the plain command pays"));
        assertEq(b.ok, a.ok, string.concat(what, ": lands exactly when the plain command does"));
        assertEq(b.ret, a.ret, string.concat(what, ": the same revert"));
        assertEq(b.out, a.out, string.concat(what, ": the same output"));
        assertEq(b.writes, a.writes, string.concat(what, ": the same storage writes"));
        assertEq(b.state, a.state, string.concat(what, ": the same storage"));
        assertEq(b.events, a.events, string.concat(what, ": the same logs"));
    }

    function _hintCall(uint256 kStar) internal pure returns (bytes memory prefix_) {
        prefix_ = abi.encodePacked(IUniPoolPairCore.swapWithHint.selector, uint256(0x40), kStar);
    }

    function test_swapExactIn_threeHops_deliversTheChainedQuote_andLeavesNothingOnTheRouter() public {
        (uint128 first, uint128 second, uint128 third) = _chain(AMOUNT_IN);
        uint256[3] memory before =
            [token1.balanceOf(address(pairBC)), tokenC.balanceOf(address(pairCA)), token0.balanceOf(trader)];

        _run(SWAP_IN, _input(AMOUNT_IN, third, _triangle(), IUniPoolModule.PaymentType.TransferFrom));

        assertEq(token0.balanceOf(recipient), third, "the recipient receives the chained quote");
        assertEq(before[2] - token0.balanceOf(trader), AMOUNT_IN, "the initiator paid the input once");
        assertEq(token1.balanceOf(address(pairBC)) - before[0], first, "the first hop's whole output fed the second");
        assertEq(tokenC.balanceOf(address(pairCA)) - before[1], second, "the second hop's whole output fed the third");
        _assertTheRouterIsEmpty();
    }

    function test_swapExactIn_threeHops_onlyTheFirstHopIsPaidByTheInitiator() public {
        _run(SWAP_IN, _input(AMOUNT_IN, 0, _triangle(), IUniPoolModule.PaymentType.TransferFrom));

        assertEq(token1.balanceOf(trader), STOCK, "the second hop did not pull the initiator's token1");
        assertEq(tokenC.balanceOf(trader), STOCK, "the third hop did not pull the initiator's tokenC");
        assertEq(token0.balanceOf(trader), STOCK - AMOUNT_IN, "the first hop pulled the input");
    }

    function test_swapExactIn_threeHops_oneWeiAboveTheChainedQuoteAsTheFloorReverts() public {
        (,, uint128 third) = _chain(AMOUNT_IN);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInsufficientOutputAmount.selector);
        _run(SWAP_IN, _input(AMOUNT_IN, third + 1, _triangle(), IUniPoolModule.PaymentType.TransferFrom));
    }

    function test_swapExactIn_threeHops_fromTheRoutersOwnBalance_spendsItWhole() public {
        (,, uint128 third) = _chain(AMOUNT_IN);
        token0.mint(address(router), AMOUNT_IN);

        _run(SWAP_IN, _input(ActionConstants.CONTRACT_BALANCE, third, _triangle(), IUniPoolModule.PaymentType.Transfer));

        assertEq(token0.balanceOf(recipient), third, "the recipient receives the chained quote");
        assertEq(token0.balanceOf(trader), STOCK, "the initiator paid nothing");
        _assertTheRouterIsEmpty();
    }

    function test_swapExactInHinted_threeHops_isThePlainCommandWhateverTheHints() public {
        bytes memory input = _input(AMOUNT_IN, 0, _triangle(), IUniPoolModule.PaymentType.TransferFrom);
        uint256[4] memory words =
            [uint256(0), type(uint256).max, uint256(5) << 32, uint256(1) | uint256(1) << 16 | uint256(1) << 32];

        for (uint256 w; w < words.length; ++w) {
            _assertHintedIsPlain(
                SWAP_IN,
                SWAP_IN_HINTED,
                input,
                words[w],
                IERC20(address(token0)),
                string.concat("word ", vm.toString(w))
            );
        }
    }

    function test_swapExactInHinted_threeHops_eachHopReadsItsOwnSixteenBitField() public {
        bytes memory input = _input(AMOUNT_IN, 0, _triangle(), IUniPoolModule.PaymentType.TransferFrom);

        vm.expectCall(address(pair), _hintCall(2), 1);
        vm.expectCall(address(pairBC), _hintCall(4), 1);
        vm.expectCall(address(pairCA), _hintCall(6), 1);
        _run(SWAP_IN_HINTED, abi.encodePacked(input, uint256(3) | uint256(5) << 16 | uint256(7) << 32));
    }

    function test_swapExactInHinted_threeHops_aFieldForTheThirdHopAloneHintsOnlyThatHop() public {
        bytes memory input = _input(AMOUNT_IN, 0, _triangle(), IUniPoolModule.PaymentType.TransferFrom);

        vm.expectCall(address(pair), abi.encodePacked(PLAIN_SWAP), 1);
        vm.expectCall(address(pairBC), abi.encodePacked(PLAIN_SWAP), 1);
        vm.expectCall(address(pairCA), abi.encodePacked(PLAIN_SWAP), 0);
        vm.expectCall(address(pairCA), _hintCall(6), 1);
        _run(SWAP_IN_HINTED, abi.encodePacked(input, uint256(7) << 32));
    }

    function test_swapExactOut_threeHops_paysTheRequestAndTheSurplusToTheInitiator() public {
        (,, uint128 third) = _chain(AMOUNT_IN);
        uint128 amountOut = third - SURPLUS;

        _run(SWAP_OUT, _input(AMOUNT_IN, amountOut, _triangle(), IUniPoolModule.PaymentType.TransferFrom));

        assertEq(token0.balanceOf(recipient), amountOut, "the recipient receives exactly the request");
        assertEq(token0.balanceOf(trader), STOCK - AMOUNT_IN + SURPLUS, "the initiator receives the surplus");
        assertEq(token1.balanceOf(trader), STOCK, "no intermediate token is refunded or pulled");
        assertEq(tokenC.balanceOf(trader), STOCK, "no intermediate token is refunded or pulled");
        _assertTheRouterIsEmpty();
    }

    function test_swapExactOut_threeHops_atTheChainedQuoteLeavesNoSurplus_andOneWeiAboveItRevertsOnTheLastPair()
        public
    {
        (,, uint128 third) = _chain(AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _run(SWAP_OUT, _input(AMOUNT_IN, third + 1, _triangle(), IUniPoolModule.PaymentType.TransferFrom));
        assertEq(token0.balanceOf(trader), STOCK, "the refused swap moved nothing");

        _run(SWAP_OUT, _input(AMOUNT_IN, third, _triangle(), IUniPoolModule.PaymentType.TransferFrom));
        assertEq(token0.balanceOf(recipient), third, "the recipient receives the whole delivery");
        assertEq(token0.balanceOf(trader), STOCK - AMOUNT_IN, "there is no surplus to refund");
        _assertTheRouterIsEmpty();
    }

    function test_swapExactOutHinted_threeHops_isThePlainCommandWhateverTheHints() public {
        (,, uint128 third) = _chain(AMOUNT_IN);
        bytes memory input = _input(AMOUNT_IN, third - SURPLUS, _triangle(), IUniPoolModule.PaymentType.TransferFrom);
        uint256[3] memory words = [type(uint256).max, uint256(5) << 32, uint256(2) | uint256(2) << 16];

        for (uint256 w; w < words.length; ++w) {
            _assertHintedIsPlain(
                SWAP_OUT,
                SWAP_OUT_HINTED,
                input,
                words[w],
                IERC20(address(token0)),
                string.concat("word ", vm.toString(w))
            );
        }
    }

    function test_swapExactInHinted_sixteenHops_everyHopIsHinted() public {
        bytes memory input = _input(SMALL_IN, 0, _backAndForth(HINT_FIELDS), IUniPoolModule.PaymentType.TransferFrom);

        vm.expectCall(address(pair), abi.encodePacked(IUniPoolPairCore.swapWithHint.selector), uint64(HINT_FIELDS));
        vm.expectCall(address(pair), abi.encodePacked(PLAIN_SWAP), 0);
        _run(SWAP_IN_HINTED, abi.encodePacked(input, type(uint256).max));

        assertGt(token0.balanceOf(recipient), 0, "the path paid its last token");
        _assertTheRouterIsEmpty();
    }

    function test_swapExactInHinted_seventeenHops_theHopPastTheSixteenFieldsRunsUnhinted() public {
        bytes memory input =
            _input(SMALL_IN, 0, _backAndForth(HINT_FIELDS + 1), IUniPoolModule.PaymentType.TransferFrom);

        vm.expectCall(address(pair), abi.encodePacked(IUniPoolPairCore.swapWithHint.selector), uint64(HINT_FIELDS));
        vm.expectCall(address(pair), abi.encodePacked(PLAIN_SWAP), 1);
        _run(SWAP_IN_HINTED, abi.encodePacked(input, type(uint256).max));

        assertGt(token1.balanceOf(recipient), 0, "the path paid its last token");
        _assertTheRouterIsEmpty();
    }

    function test_swapExactInHinted_seventeenHops_isThePlainCommandWhateverTheHints() public {
        bytes memory input =
            _input(SMALL_IN, 0, _backAndForth(HINT_FIELDS + 1), IUniPoolModule.PaymentType.TransferFrom);

        _assertHintedIsPlain(
            SWAP_IN, SWAP_IN_HINTED, input, type(uint256).max, IERC20(address(token1)), "seventeen hops, every field"
        );
        _assertHintedIsPlain(
            SWAP_IN, SWAP_IN_HINTED, input, uint256(9) << 240, IERC20(address(token1)), "seventeen hops, last field"
        );
    }
}
