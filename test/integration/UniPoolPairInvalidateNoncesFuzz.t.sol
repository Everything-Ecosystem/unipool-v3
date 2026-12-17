// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Action, Delegation } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairInvalidateNoncesFuzzTest is UniPoolPairFillFixture {
    uint256 internal constant LAST_SIGNER_PK = 0x1A57;

    address internal keeper = address(0x6EE9E8);
    address internal bystander = address(0xB75A9D);

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _signer(uint256 pkSeed) internal view returns (uint256 pk_, address signer_) {
        pk_ = bound(pkSeed, 1, SECP256K1_ORDER - 1);
        signer_ = vm.addr(pk_);
    }

    function _signedEmpty(uint256 pk, uint256 nonce, bool reusable)
        internal
        view
        returns (Delegation memory d_, bytes memory sig_)
    {
        d_ = Delegation({
            actions: new Action[](0),
            executor: keeper,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: reusable
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _v().hashDelegation(vm.addr(pk), d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_invalidateNonces_addsTheMaskToTheCallersWordAndTouchesNoOtherWord(
        uint256 pkSeed,
        uint256 wordPos,
        uint256 prior,
        uint256 mask,
        uint256 elsewhere
    ) public {
        (, address signer) = _signer(pkSeed);
        uint256 neighbour = wordPos ^ 1;
        vm.startPrank(signer);
        pair.invalidateNonces(wordPos, prior);
        pair.invalidateNonces(neighbour, elsewhere);
        vm.stopPrank();
        vm.prank(bystander);
        pair.invalidateNonces(wordPos, elsewhere);

        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.NoncesInvalidated(signer, wordPos, mask);
        vm.prank(signer);
        pair.invalidateNonces(wordPos, mask);

        assertEq(_v().getNonceBitmap(signer, wordPos), prior | mask, "the word gains the mask and keeps every set bit");
        assertEq(_v().getNonceBitmap(signer, neighbour), elsewhere, "the caller's other word is untouched");
        assertEq(_v().getNonceBitmap(bystander, wordPos), elsewhere, "another caller's same word is untouched");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_invalidateNonces_refusesADelegationOnARetiredNonce_andRunsOneOnALiveNonce(
        uint256 pkSeed,
        uint256 wordPos,
        uint256 mask,
        uint8 bit,
        bool reusable
    ) public {
        (uint256 pk, address signer) = _signer(pkSeed);
        wordPos = bound(wordPos, 0, type(uint248).max);
        vm.prank(signer);
        pair.invalidateNonces(wordPos, mask);
        uint256 nonceBit = uint256(1) << bit;
        (Delegation memory d, bytes memory sig) = _signedEmpty(pk, (wordPos << 8) | bit, reusable);
        bool retired = mask & nonceBit != 0;

        vm.prank(keeper);
        if (retired) vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, d, sig, new bytes[](0));

        assertEq(
            _v().getNonceBitmap(signer, wordPos),
            retired || !reusable ? mask | nonceBit : mask,
            "only a one-shot delegation on a live nonce adds its bit"
        );
    }

    function test_invalidateNonces_theTopBitOfTheLastWordRetiresTheLastNonceAlone() public {
        address signer = vm.addr(LAST_SIGNER_PK);
        vm.prank(signer);
        pair.invalidateNonces(type(uint248).max, 1 << 255);
        (Delegation memory last, bytes memory lastSig) = _signedEmpty(LAST_SIGNER_PK, type(uint256).max, false);
        (Delegation memory before, bytes memory beforeSig) = _signedEmpty(LAST_SIGNER_PK, type(uint256).max - 1, false);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(signer, last, lastSig, new bytes[](0));
        vm.prank(keeper);
        pair.executeFor(signer, before, beforeSig, new bytes[](0));

        assertEq(
            _v().getNonceBitmap(signer, type(uint248).max),
            (uint256(1) << 255) | (uint256(1) << 254),
            "the last word holds the retired top nonce and the one just used"
        );
        assertEq(_v().getNonceBitmap(signer, 0), 0, "word 0 is untouched");
    }
}
