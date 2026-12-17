// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Action, Delegation, LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairInvalidateNoncesBitmapTest is UniPoolPairFillFixture {
    uint256 internal constant SIGNER_PK = 0x5161E7;
    uint256 internal constant OTHER_PK = 0x0717E7;

    address internal signer;
    address internal otherSigner;
    address internal keeper = address(0x6EE9E7);
    address internal stranger = address(0x57A9);
    address internal recipient = address(0xCAFE);

    LoanId internal loanId;
    LoanId internal otherLoanId;

    function setUp() public override {
        super.setUp();
        signer = vm.addr(SIGNER_PK);
        otherSigner = vm.addr(OTHER_PK);
        (loanId,) = _openToken1Loan(signer, 1000e18, 10);
        (otherLoanId,) = _openToken1Loan(otherSigner, 1000e18, 12);
    }

    function test_invalidateNonces_keepsTheConsumedNonceOfTheSameWord() public {
        (Delegation memory consumed, bytes memory consumedSig) = _signed(SIGNER_PK, loanId, signer, 3);
        vm.prank(keeper);
        pair.executeFor(signer, consumed, consumedSig);
        assertEq(_v().getNonceBitmap(signer, 0), 1 << 3, "the delegation consumed nonce 3");

        vm.prank(signer);
        pair.invalidateNonces(0, (1 << 5) | (1 << 9));

        assertEq(_v().getNonceBitmap(signer, 0), (1 << 3) | (1 << 5) | (1 << 9), "the word keeps nonce 3 and adds 5, 9");

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, consumed, consumedSig);
    }

    function test_invalidateNonces_multiBitMaskRetiresEveryNonceOfIt() public {
        (Delegation memory five, bytes memory fiveSig) = _signed(SIGNER_PK, loanId, recipient, 5);
        (Delegation memory nine, bytes memory nineSig) = _signed(SIGNER_PK, loanId, recipient, 9);
        (Delegation memory seven, bytes memory sevenSig) = _signed(SIGNER_PK, loanId, recipient, 7);

        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.NoncesInvalidated(signer, 0, (1 << 5) | (1 << 9));
        vm.prank(signer);
        pair.invalidateNonces(0, (1 << 5) | (1 << 9));

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, five, fiveSig);
        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, nine, nineSig);

        vm.prank(keeper);
        pair.executeFor(signer, seven, sevenSig);
        assertEq(_v().getLoan(loanId).owner, recipient, "a nonce outside the mask still executes");
    }

    function test_invalidateNonces_emptyMaskOrRepeatedBitNeverRearms() public {
        (Delegation memory consumed, bytes memory consumedSig) = _signed(SIGNER_PK, loanId, signer, 3);
        vm.prank(keeper);
        pair.executeFor(signer, consumed, consumedSig);

        vm.startPrank(signer);
        pair.invalidateNonces(0, 0);
        pair.invalidateNonces(0, 1 << 3);
        vm.stopPrank();

        assertEq(_v().getNonceBitmap(signer, 0), 1 << 3, "neither call cleared the consumed bit");
        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, consumed, consumedSig);
    }

    function test_invalidateNonces_byAStranger_leavesTheSignersWordAndDelegationsUntouched() public {
        (Delegation memory pending, bytes memory pendingSig) = _signed(SIGNER_PK, loanId, recipient, 7);

        vm.prank(stranger);
        pair.invalidateNonces(0, type(uint256).max);

        assertEq(_v().getNonceBitmap(stranger, 0), type(uint256).max, "the stranger retired its own word");
        assertEq(_v().getNonceBitmap(signer, 0), 0, "the signer's word is untouched");
        assertEq(_v().getNonceBitmap(otherSigner, 0), 0, "another signer's word is untouched");

        vm.prank(keeper);
        pair.executeFor(signer, pending, pendingSig);
        assertEq(_v().getLoan(loanId).owner, recipient, "the signer's pending delegation still executes");
        assertEq(_v().getNonceBitmap(signer, 0), 1 << 7, "and consumes its own nonce");
    }

    function test_invalidateNonces_bySigner_leavesAnotherSignersDelegationExecutable() public {
        (Delegation memory others, bytes memory othersSig) = _signed(OTHER_PK, otherLoanId, recipient, 4);

        vm.prank(signer);
        pair.invalidateNonces(0, 1 << 4);

        assertEq(_v().getNonceBitmap(otherSigner, 0), 0, "the other signer's word is untouched");
        vm.prank(keeper);
        pair.executeFor(otherSigner, others, othersSig);
        assertEq(_v().getLoan(otherLoanId).owner, recipient, "the other signer's nonce 4 is still live");
    }

    function test_invalidateNonces_touchesOnlyTheNamedWord() public {
        (Delegation memory consumed, bytes memory consumedSig) = _signed(SIGNER_PK, loanId, signer, 3);
        vm.prank(keeper);
        pair.executeFor(signer, consumed, consumedSig);
        (Delegation memory high, bytes memory highSig) = _signed(SIGNER_PK, loanId, recipient, 256 + 2);
        (Delegation memory low, bytes memory lowSig) = _signed(SIGNER_PK, loanId, recipient, 2);

        vm.prank(signer);
        pair.invalidateNonces(1, 1 << 2);

        assertEq(_v().getNonceBitmap(signer, 0), 1 << 3, "word 0 keeps only the consumed nonce");
        assertEq(_v().getNonceBitmap(signer, 1), 1 << 2, "word 1 holds the retired nonce");

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, high, highSig);

        vm.prank(keeper);
        pair.executeFor(signer, low, lowSig);
        assertEq(_v().getLoan(loanId).owner, recipient, "nonce 2 of word 0 is still live");
    }

    function _signed(uint256 pk, LoanId id, address to, uint256 nonce)
        internal
        view
        returns (Delegation memory d_, bytes memory sig_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(id, to) });
        d_ = Delegation({
            actions: actions,
            executor: keeper,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 30 days),
            reusable: false
        });
        address account = vm.addr(pk);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _v().hashDelegation(account, d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }
}
