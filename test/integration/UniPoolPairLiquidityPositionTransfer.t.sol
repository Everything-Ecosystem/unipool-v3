// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Action, Delegation, FlipCell, LiquidityPosition } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLiquidityTransferCallback } from "../../src/interfaces/IUniPoolPairLiquidityTransferCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { Vm } from "forge-std/Vm.sol";
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract LiquidityTransferReceiver is IUniPoolPairLiquidityTransferCallback {
    enum Mode {
        Record,
        Refuse,
        Reenter
    }

    IUniPoolPair internal immutable PAIR;
    bool internal immutable REPORTS;
    Mode internal mode;

    uint256 public calls;
    address public lastCaller;
    address public lastFrom;
    int24 public lastTick;
    uint128 public lastShares;
    bytes public lastData;
    uint128 public sharesBooked;

    constructor(IUniPoolPair pair, bool reports) {
        PAIR = pair;
        REPORTS = reports;
    }

    function setMode(Mode next) external {
        mode = next;
    }

    function supportsInterface(bytes4 interfaceId) external view returns (bool) {
        return REPORTS
            && (interfaceId == type(IUniPoolPairLiquidityTransferCallback).interfaceId
                || interfaceId == type(IERC165).interfaceId);
    }

    function uniPoolPairLiquidityTransferCallback(address from, int24 tick, uint128 shares, bytes calldata data)
        external
    {
        if (mode == Mode.Refuse) revert("refused");
        if (mode == Mode.Reenter) PAIR.closeLiquidity(tick, 1e18, address(0));
        calls++;
        lastCaller = msg.sender;
        lastFrom = from;
        lastTick = tick;
        lastShares = shares;
        lastData = data;
        sharesBooked = PAIR.getLiquidityPosition(address(this), tick).shares;
    }
}

contract UniPoolPairLiquidityPositionTransferTest is UniPoolPairLiquidityPositionFixture {
    uint128 internal constant BID = 10_000e18 + 123_456_789_123;
    uint128 internal constant ASK = 4000e18 + 987_654_321_987;
    uint256 internal constant SIGNER_PK = 0x7A11;
    address internal dave = address(0xD4);

    LiquidityTransferReceiver internal receiver;
    LiquidityTransferReceiver internal silentReceiver;

    function setUp() public override {
        super.setUp();
        receiver = new LiquidityTransferReceiver(_views(), true);
        silentReceiver = new LiquidityTransferReceiver(_views(), false);
        holders.push(dave);
        holders.push(address(receiver));
        holders.push(address(silentReceiver));
        holders.push(vm.addr(SIGNER_PK));
    }

    function _sharedTwoSided(int24 tick) internal {
        _deposit(alice, tick, BID, 0);
        _deposit(carol, tick, ASK, 0);
        _fill(true, tick, 3000e18 + 7_777_777);
        (uint256 x0, uint256 x1) = _legs(tick);
        assertGt(x0, 0, "token0 leg resting");
        assertGt(x1, 0, "token1 leg booked by the flip");
    }

    function _transfer(address from, int24 tick, uint128 shares, address to) internal {
        vm.prank(from);
        pair.transferLiquidity(tick, shares, to, "");
        _ok("transfer");
    }

    function _pause(uint64 flags) internal {
        vm.prank(address(factory));
        pair.setPaused(flags, true);
    }

    function _signed(Action[] memory actions, address executor) internal view returns (Delegation memory d_) {
        d_ = Delegation({
            actions: actions, executor: executor, nonce: 11, deadline: uint40(vm.getBlockTimestamp()), reusable: false
        });
    }

    function _signature(Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, pair.hashDelegation(vm.addr(SIGNER_PK), d));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _transferAction(int24 tick, uint128 shares, address to, bytes memory data)
        internal
        pure
        returns (Action[] memory actions_)
    {
        actions_ = new Action[](1);
        actions_[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LIQUIDITY), data: abi.encode(tick, shares, to, data)
        });
    }

    function _sharedTwoSidedPastTheSpot() internal returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = st - 3;
        _sharedTwoSided(tick_);
        factory.setFillTicks(1, 1, _pairs());
        token0.mint(maker, BID);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, st, BID, false, address(0));
        vm.stopPrank();
        _swapDir(true, 200_000e18);
        assertLt(pair.spotWad(), TickMath._calcPriceAtTick(tick_ - 1, tickGrid), "the spot ran a tick past the cell");
    }

    function _assertACloseCannotReenter(int24 tick) internal {
        uint256 snapshot = vm.snapshotState();
        (uint256 paid0, uint256 paid1) = _close(alice, tick, 1e18);
        assertGt(paid0, 0, "alice was paid token0");
        assertGt(paid1, 0, "alice was paid token1");
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeLiquidity(tick, uint128(paid0), uint128(paid1), 0, address(0));
        vm.revertToState(snapshot);
    }

    function test_transferLiquidity_movesAPositionTheSpotLeft_thatACloseCouldNotReenter() public {
        int24 tick = _sharedTwoSidedPastTheSpot();
        (uint256 owed0, uint256 owed1) = _views().previewLiquidityClose(alice, tick, 1e18);
        (uint256 carol0, uint256 carol1) = _views().previewLiquidityClose(carol, tick, 1e18);
        _assertACloseCannotReenter(tick);

        uint128 shares = uint128(_liveShares(alice, tick));
        _transfer(alice, tick, shares, bob);
        assertEq(_liveShares(alice, tick), 0, "alice holds nothing");
        assertEq(_liveShares(bob, tick), shares, "bob holds alice's shares");
        {
            (uint256 after0, uint256 after1) = _views().previewLiquidityClose(carol, tick, 1e18);
            assertEq(after0, carol0, "carol's token0 claim is untouched");
            assertEq(after1, carol1, "carol's token1 claim is untouched");
            (after0, after1) = _views().previewLiquidityClose(bob, tick, 1e18);
            assertEq(after0, owed0, "bob's token0 claim is alice's");
            assertEq(after1, owed1, "bob's token1 claim is alice's");
        }
        (uint256 got0, uint256 got1) = _close(bob, tick, 1e18);
        assertEq(got0, owed0, "bob is paid alice's token0");
        assertEq(got1, owed1, "bob is paid alice's token1");
    }

    function _assertCellUnchanged(int24 tick, FlipCell memory cellBefore, uint256[2] memory potsBefore) internal view {
        FlipCell memory cellAfter = _cell(tick);
        assertEq(cellAfter.totalShares, cellBefore.totalShares, "supply unchanged");
        assertEq(cellAfter.generation, cellBefore.generation, "generation unchanged");
        assertEq(cellAfter.idle0, cellBefore.idle0, "token0 idle unchanged");
        assertEq(cellAfter.idle1, cellBefore.idle1, "token1 idle unchanged");
        assertEq(_dead(true, tick).potNorm, potsBefore[0], "token0 pot unchanged");
        assertEq(_dead(false, tick).potNorm, potsBefore[1], "token1 pot unchanged");
    }

    function _claims(address who, int24 tick) internal view returns (uint256[2] memory claims_) {
        (claims_[0], claims_[1]) = _views().previewLiquidityClose(who, tick, 1e18);
    }

    function test_transferLiquidity_partialMovesSharesOnly_theCellUnchanged() public {
        int24 tick = _spotTick();
        _sharedTwoSided(tick);
        FlipCell memory cellBefore = _cell(tick);
        uint256[2] memory potsBefore = [_dead(true, tick).potNorm, _dead(false, tick).potNorm];
        uint256[2] memory aliceBefore = _claims(alice, tick);
        uint256[2] memory carolBefore = _claims(carol, tick);
        uint128 aliceShares = uint128(_liveShares(alice, tick));
        uint128 moved = aliceShares / 3;

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.LiquidityTransferred(
            alice, bob, tick, moved, aliceShares - moved, moved, cellBefore.generation
        );
        _transfer(alice, tick, moved, bob);

        _assertCellUnchanged(tick, cellBefore, potsBefore);
        assertEq(_liveShares(alice, tick), aliceShares - moved, "alice keeps the rest");
        assertEq(_liveShares(bob, tick), moved, "bob holds the moved shares");
        uint256[2] memory carolAfter = _claims(carol, tick);
        assertEq(carolAfter[0], carolBefore[0], "carol's token0 claim is untouched");
        assertEq(carolAfter[1], carolBefore[1], "carol's token1 claim is untouched");
        uint256[2] memory aliceAfter = _claims(alice, tick);
        uint256[2] memory bobAfter = _claims(bob, tick);
        assertLe(aliceAfter[0] + bobAfter[0], aliceBefore[0], "the split never claims more token0 than alice did");
        assertLe(aliceAfter[1] + bobAfter[1], aliceBefore[1], "the split never claims more token1 than alice did");

        (uint256 got0, uint256 got1) = _close(bob, tick, 1e18);
        assertEq(got0, bobAfter[0], "bob is paid his token0 preview");
        assertEq(got1, bobAfter[1], "bob is paid his token1 preview");
        _close(alice, tick, 1e18);
        _close(carol, tick, 1e18);
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0 + x1, 0, "the last redeemer empties the cell");
    }

    function test_transferLiquidity_addsToTheRecipientsLivePosition() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        (uint128 bobShares,,) = _deposit(bob, tick, ASK, 0);
        uint128 moved = uint128(_liveShares(alice, tick) / 2);
        uint64 generation = _cell(tick).generation;
        _transfer(alice, tick, moved, bob);
        LiquidityPosition memory p = _position(bob, tick);
        assertEq(p.shares, bobShares + moved, "the move adds to bob's live shares");
        assertEq(p.generation, generation, "bob stays in the cell's generation");
    }

    function test_transferLiquidity_repeatedMovesAddUpPerTick() public {
        int24 high = _spotTick() - 2;
        int24 low = high - 3;
        _deposit(alice, high, BID, 0);
        _deposit(alice, low, ASK, 0);
        _transfer(alice, low, 1e18, dave);
        _transfer(alice, high, 1e18, dave);
        _transfer(alice, low, 1e18, dave);
        assertEq(_liveShares(dave, low), 2e18, "both moves at low add up");
        assertEq(_liveShares(dave, high), 1e18, "the move at high lands at high");
    }

    function test_transferLiquidity_wholePositionLeavesTheSenderEmpty() public {
        int24 tick = _spotTick() - 2;
        (uint128 shares,,) = _deposit(alice, tick, BID, 0);
        _transfer(alice, tick, shares, bob);
        LiquidityPosition memory p = _position(alice, tick);
        assertEq(p.shares, 0, "alice holds nothing");
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.closeLiquidity(tick, 1e18, address(0));
        (uint256 paid0,) = _close(bob, tick, 1e18);
        assertEq(paid0, BID, "bob redeems the whole deposit");
    }

    function test_transferLiquidity_gates() public {
        int24 tick = _spotTick() - 2;
        (uint128 shares,,) = _deposit(alice, tick, BID, 0);
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        pair.transferLiquidity(tick, 1, address(0), "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        pair.transferLiquidity(tick, 1, alice, "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.transferLiquidity(tick, 0, bob, "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.transferLiquidity(tick, shares + 1, bob, "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.transferLiquidity(tick - 1, 1, bob, "");
        vm.stopPrank();
        assertEq(_liveShares(alice, tick), shares, "no refused move touched the position");
        assertEq(_liveShares(bob, tick), 0, "no refused move credited bob");
    }

    function test_transferLiquidity_onlyTheActorsOwnSharesMove() public {
        int24 tick = _spotTick() - 2;
        (uint128 aliceShares,,) = _deposit(alice, tick, BID, 0);
        vm.prank(carol);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.transferLiquidity(tick, 1, bob, "");
        (uint128 carolShares,,) = _deposit(carol, tick, ASK, 0);
        vm.prank(carol);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.transferLiquidity(tick, carolShares + 1, bob, "");
        _transfer(carol, tick, carolShares, bob);
        assertEq(_liveShares(alice, tick), aliceShares, "alice's shares never move for carol");
        assertEq(_liveShares(bob, tick), carolShares, "only carol's shares moved");
    }

    function test_transferLiquidity_revertsUnderItsOwnBitAndTheOrderExitGroup() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        assertEq(Constants.PAUSE_TRANSFER_LIQUIDITY, uint64(1) << 29, "the next free bit");
        assertTrue(
            Constants.PAUSE_ORDER_EXIT_GROUP & Constants.PAUSE_TRANSFER_LIQUIDITY != 0, "in the order exit group"
        );
        uint256 snapshot = vm.snapshotState();
        _pause(Constants.PAUSE_TRANSFER_LIQUIDITY);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_TRANSFER_LIQUIDITY)
        );
        pair.transferLiquidity(tick, 1e18, bob, "");
        _close(alice, tick, 0.5e18);
        vm.revertToState(snapshot);

        _pause(Constants.PAUSE_ORDER_EXIT_GROUP);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_TRANSFER_LIQUIDITY)
        );
        pair.transferLiquidity(tick, 1e18, bob, "");
        vm.revertToState(snapshot);

        _pause(Constants.PAUSE_CLOSE_LIQUIDITY | Constants.PAUSE_ENTRY);
        _transfer(alice, tick, 1e18, bob);
        assertEq(_liveShares(bob, tick), 1e18, "a move needs neither deposits nor closes open");
    }

    function test_transferLiquidity_callsAReportingRecipientAfterTheBooking() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        bytes memory data = abi.encode(uint256(42), "nft");
        vm.prank(alice);
        pair.transferLiquidity(tick, 3e18, address(receiver), data);
        _ok("callback");
        assertEq(receiver.calls(), 1, "called once");
        assertEq(receiver.lastCaller(), address(pair), "called by the pair");
        assertEq(receiver.lastFrom(), alice, "from the sender");
        assertEq(receiver.lastTick(), tick, "the cell's tick");
        assertEq(receiver.lastShares(), 3e18, "the shares moved");
        assertEq(receiver.lastData(), data, "the sender's data");
        assertEq(receiver.sharesBooked(), 3e18, "the shares were booked before the call");
    }

    function test_transferLiquidity_neverCallsANonReportingRecipientOrAnEoa() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        _transfer(alice, tick, 1e18, address(silentReceiver));
        assertEq(silentReceiver.calls(), 0, "no call without the interface");
        assertEq(_liveShares(address(silentReceiver), tick), 1e18, "the shares are booked all the same");
        _transfer(alice, tick, 1e18, dave);
        assertEq(_liveShares(dave, tick), 1e18, "an EOA receives without a call");
    }

    function test_transferLiquidity_aRefusingRecipientUndoesTheMove() public {
        int24 tick = _spotTick() - 2;
        (uint128 shares,,) = _deposit(alice, tick, BID, 0);
        receiver.setMode(LiquidityTransferReceiver.Mode.Refuse);
        vm.prank(alice);
        vm.expectRevert(bytes("refused"));
        pair.transferLiquidity(tick, 1e18, address(receiver), "");
        assertEq(_liveShares(alice, tick), shares, "alice keeps every share");
        assertEq(_liveShares(address(receiver), tick), 0, "the recipient holds nothing");
    }

    function test_transferLiquidity_theCallbackRunsUnderThePairsLock() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        receiver.setMode(LiquidityTransferReceiver.Mode.Reenter);
        vm.prank(alice);
        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        pair.transferLiquidity(tick, 1e18, address(receiver), "");
    }

    function test_executeFor_transferLiquidityBySignature_callsBackWithTheSigner() public {
        address signer = vm.addr(SIGNER_PK);
        int24 tick = _spotTick();
        _deposit(signer, tick, BID, 0);
        _fill(true, tick, 3000e18);
        uint128 shares = uint128(_liveShares(signer, tick) / 2);
        (uint256 owed0, uint256 owed1) = _views().previewLiquidityClose(signer, tick, 0.5e18);
        Delegation memory d = _signed(_transferAction(tick, shares, address(receiver), "x"), address(this));
        pair.executeFor(signer, d, _signature(d));
        _ok("delegated transfer");
        assertEq(_liveShares(address(receiver), tick), shares, "the recipient holds the signer's shares");
        assertEq(receiver.lastFrom(), signer, "the callback names the signer, not the executor");
        assertEq(receiver.lastData(), bytes("x"), "the signed data");
        (uint256 got0, uint256 got1) = _views().previewLiquidityClose(address(receiver), tick, 1e18);
        assertEq(got0, owed0, "the recipient's token0 claim is the signer's half");
        assertEq(got1, owed1, "the recipient's token1 claim is the signer's half");
    }

    function test_executeFor_ownBatchTransfersLiquidity() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        Delegation memory d = _signed(_transferAction(tick, 2e18, bob, ""), address(0));
        vm.prank(alice);
        pair.executeFor(alice, d, "");
        _ok("own batch");
        assertEq(_liveShares(bob, tick), 2e18, "the batch moved alice's shares");
    }

    function test_executeFor_transferLiquidityRefusesAnUnpinnedRecipient_andTheDoorBit() public {
        address signer = vm.addr(SIGNER_PK);
        int24 tick = _spotTick() - 2;
        _deposit(signer, tick, BID, 0);
        Delegation memory unpinned = _signed(_transferAction(tick, 1e18, bob, ""), address(0));
        bytes memory sig = _signature(unpinned);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(signer, unpinned, sig);
        Delegation memory pinned = _signed(_transferAction(tick, 1e18, bob, ""), address(this));
        sig = _signature(pinned);
        _pause(Constants.PAUSE_TRANSFER_LIQUIDITY);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_TRANSFER_LIQUIDITY)
        );
        pair.executeFor(signer, pinned, sig);
    }
}

contract UniPoolPairLiquidityPositionTransferGenerationTest is RegisteredWeightFixture {
    using FixedPointMathLib for uint256;

    function setUp() public {
        _deploy(18, 8, 1e30, 1e9);
    }

    function _staleAt(int24 tick) internal returns (uint256 sat_, uint256 minted_) {
        sat_ = uint256(1e10).fullMulDiv(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e18);
        _placeLiquidity(makerA, uint128(sat_ * 3 / 2), 0, tick);
        _place(makerB, uint128(sat_ * 1000), tick, false);
        _fillDeadFraction(tick, 4000);
        _fill(tick, uint128(2000));
        assertEq(_cell(tick).idle1 + _view().getExecBucketDead(tick, false).potNorm, 0, "nothing reached token1");
        assertGt(_cell(tick).totalShares, 0, "the valueless cell still has shares");
        uint64 generation = _cell(tick).generation;
        minted_ = _placeLiquidity(makerC, uint128(sat_ * 2), 0, tick);
        assertEq(_cell(tick).generation, generation + 1, "the deposit started a new generation");
        assertGt(_view().getLiquidityPosition(makerA, tick).shares, 0, "makerA's stale shares are still stored");
        _assertPoolNotShort();
    }

    function test_transferLiquidity_refusesAStalePosition() public {
        int24 tick = _spotTick();
        _staleAt(tick);
        vm.prank(makerA);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.transferLiquidity(tick, 1, makerB, "");
    }

    function test_transferLiquidity_overwritesTheRecipientsStalePosition() public {
        int24 tick = _spotTick();
        (, uint256 minted) = _staleAt(tick);
        uint128 moved = uint128(minted / 2);
        uint64 generation = _cell(tick).generation;
        vm.prank(makerC);
        pair.transferLiquidity(tick, moved, makerA, "");
        _assertPoolNotShort();
        LiquidityPosition memory p = _view().getLiquidityPosition(makerA, tick);
        assertEq(p.generation, generation, "makerA joins the cell's generation");
        assertEq(p.shares, moved, "the stale shares are overwritten, not added to");
        assertEq(
            uint256(p.shares) + _view().getLiquidityPosition(makerC, tick).shares,
            _cell(tick).totalShares,
            "the live positions still sum to the supply"
        );
        (uint256 owed0, uint256 owed1) = _view().previewLiquidityClose(makerA, tick, 1e18);
        (uint256 got0, uint256 got1) = _close(makerA, tick);
        assertEq(got0, owed0, "makerA is paid its token0 preview");
        assertEq(got1, owed1, "makerA is paid its token1 preview");
        _assertPoolNotShort();
        _close(makerC, tick);
        _assertPoolNotShort();
    }

    function test_valuelessCellStartsANewGeneration_andTheOldPositionHoldsNothing() public {
        int24 tick = _spotTick();
        uint256 sat = uint256(1e10).fullMulDiv(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e18);
        _placeLiquidity(makerA, uint128(sat * 3 / 2), 0, tick);
        _place(makerB, uint128(sat * 1000), tick, false);
        _fillDeadFraction(tick, 4000);
        assertEq(_view().getExecTickVersionDead(tick, true), 0, "the first fill stays partial");
        assertEq(_cell(tick).idle1 + _view().getExecBucketDead(tick, false).potNorm, 0, "the pot's share floored away");
        _fill(tick, uint128(2000));
        assertEq(_view().getExecTickVersionDead(tick, true), 1, "the second fill consumed the bucket");
        assertEq(_cell(tick).idle1 + _view().getExecBucketDead(tick, false).potNorm, 0, "nothing reached token1");
        assertGt(_cell(tick).totalShares, 0, "the valueless cell still has shares");
        _assertPoolNotShort();

        uint64 generation = _cell(tick).generation;
        int24 freshTick = _spotTick();
        assertEq(freshTick, tick, "the spot stays at the tick");
        vm.recordLogs();
        (uint128 minted) = uint128(_placeLiquidity(makerC, uint128(sat * 2), 0, tick));
        assertEq(_cell(tick).generation, generation + 1, "the deposit started a new generation");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.LiquidityDeposited.selector) continue;
            (,,, uint128 positionShares, uint64 eventGeneration) =
                abi.decode(logs[i].data, (uint128, uint128, uint128, uint128, uint64));
            assertEq(positionShares, minted, "the event carries the position's new-generation total");
            assertEq(eventGeneration, generation + 1, "the event carries the new generation");
            seen = true;
        }
        assertTrue(seen, "the deposit emitted its snapshot");
        assertEq(_cell(tick).totalShares, minted, "the new generation holds only the new shares");
        vm.prank(makerA);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.closeLiquidity(tick, 1e18, address(0));
        _close(makerC, tick);
        _assertPoolNotShort();
    }
}
