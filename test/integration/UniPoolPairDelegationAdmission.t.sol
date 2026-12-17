// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { Action, Delegation, FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairDelegationAdmissionTest is UniPoolPairFillFixture {
    uint256 internal constant SIGNER_PK = 0x5161E;
    uint256 internal constant WRONG_PK = 0xBAD;
    uint128 internal constant SIZE = 100e18;
    uint128 internal constant FILL = 10e18;
    uint256 internal constant NONCE = 300;
    uint256 internal constant HALF = 0.5e18;

    address internal signer;
    address internal executor = address(0x5EED);
    address internal recipient = address(0xCAFE);
    address internal mallory = address(0xBAD);

    function setUp() public override {
        super.setUp();
        signer = vm.addr(SIGNER_PK);
        _fund(signer);
        _fund(executor);
        _fund(mallory);
        _fund(taker);
    }

    function test_executeFor_admitsAtItsDeadlineSecond_andRefusesTheNextSecond() public {
        int24 tick = _spotTick() - 4;
        uint256 first = _placeOrder(tick);
        uint256 second = _placeOrder(tick);
        uint40 deadline = uint40(vm.getBlockTimestamp() + 1 days);
        Delegation memory early = _delegation(_one(_cancel(first, recipient)), executor, NONCE, false);
        Delegation memory late = _delegation(_one(_cancel(second, recipient)), executor, NONCE + 1, false);
        early.deadline = deadline;
        late.deadline = deadline;

        bytes memory earlySig = _sign(SIGNER_PK, early);
        vm.warp(deadline);
        vm.prank(executor);
        pair.executeFor(signer, early, earlySig);
        assertEq(token0.balanceOf(recipient), SIZE, "the deadline second itself is admitted");
        assertTrue(_nonceUsed(NONCE), "the admitted delegation consumed its nonce");

        vm.warp(uint256(deadline) + 1);
        _expectRefused(executor, late, _sign(SIGNER_PK, late), IUniPoolPairCore.UniPoolPairDeadline.selector);
        assertEq(token0.balanceOf(recipient), SIZE, "one second past the deadline nothing runs");
    }

    function test_executeFor_oneShotAdmission_reportsTheFirstFailingCheckInTheDocumentedOrder() public {
        uint256 id = _placeOrder(_spotTick() - 4);
        _invalidate(NONCE);
        Delegation memory d = _delegation(_one(_cancel(id, recipient)), executor, NONCE, false);
        d.deadline = uint40(vm.getBlockTimestamp() - 1);

        _expectRefused(mallory, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairDeadline.selector);
        d.deadline = uint40(vm.getBlockTimestamp());
        _expectRefused(mallory, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        _expectRefused(executor, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        d.nonce = NONCE + 1;
        _expectRefused(executor, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairUnauthorized.selector);

        bytes memory sig = _sign(SIGNER_PK, d);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        assertEq(token0.balanceOf(recipient), SIZE, "the delegation runs once every check passes");
        assertTrue(_nonceUsed(NONCE + 1), "the one-shot nonce is consumed");
    }

    function test_executeFor_reusableAdmission_reportsTheFirstFailingCheckInTheDocumentedOrder() public {
        uint256 id = _placeOrder(_spotTick() - 4);
        _invalidate(NONCE);
        Delegation memory d = _delegation(_one(_cancel(id, recipient)), address(0), NONCE, true);
        d.deadline = uint40(vm.getBlockTimestamp() - 1);

        _expectRefused(mallory, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairDeadline.selector);
        d.deadline = uint40(vm.getBlockTimestamp());
        _expectRefused(mallory, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        d.executor = executor;
        _expectRefused(mallory, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        _expectRefused(executor, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        d.nonce = NONCE + 1;
        _expectRefused(executor, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairUnauthorized.selector);

        bytes memory sig = _sign(SIGNER_PK, d);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        assertEq(token0.balanceOf(recipient), SIZE, "the delegation runs once every check passes");
        assertFalse(_nonceUsed(NONCE + 1), "a reusable delegation consumes no nonce");
    }

    function test_executeFor_signerSubmittingItsOwnSignature_consumesTheNonceAndRefusesAReplay() public {
        int24 tick = _spotTick() - 4;
        uint256 first = _placeOrder(tick);
        uint256 second = _placeOrder(tick);
        Delegation memory d = _delegation(_one(_cancel(first, recipient)), signer, NONCE, false);
        bytes memory sig = _sign(SIGNER_PK, d);

        vm.prank(signer);
        pair.executeFor(signer, d, sig);
        assertEq(token0.balanceOf(recipient), SIZE, "the signer's own signed submission runs");
        assertTrue(_nonceUsed(NONCE), "a signed submission consumes its nonce even from the signer");

        _expectRefused(signer, d, sig, IUniPoolPairCore.UniPoolPairInvalidNonce.selector);

        Delegation memory next = _delegation(_one(_cancel(second, recipient)), signer, NONCE, false);
        _expectRefused(signer, next, _sign(SIGNER_PK, next), IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        vm.prank(signer);
        pair.executeFor(signer, next, "");
        assertEq(token0.balanceOf(recipient), 2 * SIZE, "the same actions as an own batch skip the nonce");
    }

    function test_executeFor_signerSubmittingItsOwnSignature_isRefusedPastTheDeadline_whereItsOwnBatchRuns() public {
        uint256 id = _placeOrder(_spotTick() - 4);
        Delegation memory d = _delegation(_one(_cancel(id, recipient)), signer, NONCE, false);
        d.deadline = uint40(vm.getBlockTimestamp() - 1);

        _expectRefused(signer, d, _sign(SIGNER_PK, d), IUniPoolPairCore.UniPoolPairDeadline.selector);
        _assertOwnBatchRuns(d);
    }

    function test_executeFor_signerSubmittingItsOwnSignature_isRefusedUnderAnotherExecutorPin_whereItsOwnBatchRuns()
        public
    {
        uint256 id = _placeOrder(_spotTick() - 4);
        Delegation memory d = _delegation(_one(_cancel(id, recipient)), executor, NONCE, false);

        _expectRefused(signer, d, _sign(SIGNER_PK, d), IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        _assertOwnBatchRuns(d);
    }

    function test_executeFor_signerSubmittingItsOwnUnpinnedSignature_paysNoThirdParty_whereItsOwnBatchDoes() public {
        uint256 id = _placeOrder(_spotTick() - 4);
        Delegation memory d = _delegation(_one(_cancel(id, recipient)), address(0), NONCE, false);

        _expectRefused(signer, d, _sign(SIGNER_PK, d), IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        _assertOwnBatchRuns(d);
    }

    function test_executeFor_signerSubmittingAnotherKeysSignature_isRefused_whereItsOwnBatchRuns() public {
        uint256 id = _placeOrder(_spotTick() - 4);
        Delegation memory d = _delegation(_one(_cancel(id, recipient)), signer, NONCE, false);

        _expectRefused(signer, d, _sign(WRONG_PK, d), IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        _assertOwnBatchRuns(d);
    }

    function test_executeFor_aSignatureMadeOnAnotherChainId_isRefused() public {
        uint256 id = _placeOrder(_spotTick() - 4);
        Delegation memory d = _delegation(_one(_cancel(id, recipient)), executor, NONCE, false);
        uint256 home = vm.getChainId();
        bytes32 homeDigest = _views().hashDelegation(signer, d);
        bytes memory homeSig = _sign(SIGNER_PK, d);

        vm.chainId(home + 1);
        (,,, uint256 domainChainId,,,) = pair.eip712Domain();
        assertEq(domainChainId, home + 1, "the signing domain follows the live chain id");
        assertTrue(_views().hashDelegation(signer, d) != homeDigest, "the digest follows the live chain id");
        bytes memory otherSig = _sign(SIGNER_PK, d);
        _expectRefused(executor, d, homeSig, IUniPoolPairCore.UniPoolPairUnauthorized.selector);

        vm.chainId(home);
        assertEq(
            _views().hashDelegation(signer, d), homeDigest, "back on the signing chain the digest is the signed one"
        );
        _expectRefused(executor, d, otherSig, IUniPoolPairCore.UniPoolPairUnauthorized.selector);

        vm.prank(executor);
        pair.executeFor(signer, d, homeSig);
        assertEq(token0.balanceOf(recipient), SIZE, "the signature runs on the chain it was made for");
        assertTrue(_nonceUsed(NONCE), "and consumes its nonce there");
    }

    function test_executeFor_cancelCollectAndClose_emitTheSignerAsTheActor() public {
        int24 tick = _spotTick();
        uint256 filled = _placeOrder(tick);
        uint256 resting = _placeOrder(tick - 3);
        int24 cellTick = tick - 4;
        vm.prank(signer);
        pair.placeLiquidity(cellTick, SIZE, 0, 0, address(0));
        _fillAtTick(tick, FILL);

        Action[] memory actions = new Action[](3);
        actions[0] = _act(IUniPoolPairCore.ActionKind.COLLECT_ORDER, abi.encode(filled, recipient));
        actions[1] = _cancel(resting, recipient);
        actions[2] = _act(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY, abi.encode(cellTick, HALF, recipient));
        Delegation memory d = _delegation(actions, executor, NONCE, false);
        bytes memory sig = _sign(SIGNER_PK, d);

        vm.recordLogs();
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            _actorOf(logs, IUniPoolPairCore.OrderCollected.selector, bytes32(filled)),
            signer,
            "OrderCollected names the signer, not the executor"
        );
        assertEq(
            _actorOf(logs, IUniPoolPairCore.OrderCancelled.selector, bytes32(resting)),
            signer,
            "OrderCancelled names the signer, not the executor"
        );
        assertEq(
            _actorOf(logs, IUniPoolPairCore.LiquidityRedeemed.selector, bytes32(uint256(int256(cellTick)))),
            signer,
            "LiquidityRedeemed names the signer, not the executor"
        );
    }

    function _fund(address who) internal {
        token0.mint(who, 1_000_000e18);
        token1.mint(who, 1_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _placeOrder(int24 tick) internal returns (uint256 id_) {
        vm.prank(signer);
        (id_,) = pair.placeOrderTracked(true, tick, SIZE, false, address(0));
    }

    function _fillAtTick(int24 tick, uint128 amountIn) internal {
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
    }

    function _invalidate(uint256 nonce) internal {
        vm.prank(signer);
        pair.invalidateNonces(nonce >> 8, 1 << (nonce & 0xff));
        assertTrue(_nonceUsed(nonce), "arrangement: the nonce is invalidated");
    }

    function _act(IUniPoolPairCore.ActionKind kind, bytes memory data) internal pure returns (Action memory a_) {
        a_ = Action({ kind: uint8(kind), data: data });
    }

    function _one(Action memory a) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = a;
    }

    function _cancel(uint256 orderId, address to) internal pure returns (Action memory a_) {
        a_ = _act(IUniPoolPairCore.ActionKind.CANCEL_ORDER, abi.encode(orderId, uint256(0), false, to));
    }

    function _delegation(Action[] memory actions, address exec, uint256 nonce, bool reusable)
        internal
        view
        returns (Delegation memory d_)
    {
        d_ = Delegation({
            actions: actions,
            executor: exec,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: reusable
        });
    }

    function _sign(uint256 pk, Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _views().hashDelegation(signer, d));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _nonceUsed(uint256 nonce) internal view returns (bool used_) {
        used_ = _views().getNonceBitmap(signer, nonce >> 8) & (1 << (nonce & 0xff)) != 0;
    }

    function _expectRefused(address caller, Delegation memory d, bytes memory sig, bytes4 selector) internal {
        bool usedBefore = _nonceUsed(d.nonce);
        uint256 paidBefore = token0.balanceOf(recipient);
        vm.prank(caller);
        vm.expectRevert(selector);
        pair.executeFor(signer, d, sig);
        assertEq(_nonceUsed(d.nonce), usedBefore, "a refused admission leaves the nonce bit as it was");
        assertEq(token0.balanceOf(recipient), paidBefore, "a refused admission runs no action");
    }

    function _assertOwnBatchRuns(Delegation memory d) internal {
        vm.prank(signer);
        pair.executeFor(signer, d, "");
        assertEq(token0.balanceOf(recipient), SIZE, "the same delegation as the signer's own batch runs");
        assertFalse(_nonceUsed(d.nonce), "an own batch consumes no nonce");
    }

    function _actorOf(Vm.Log[] memory logs, bytes32 topic0, bytes32 key) internal view returns (address actor_) {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length < 3) continue;
            if (logs[i].topics[0] != topic0 || logs[i].topics[2] != key) continue;
            actor_ = address(uint160(uint256(logs[i].topics[1])));
            ++seen;
        }
        assertEq(seen, 1, "exactly one matching event");
    }
}
