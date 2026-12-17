// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC1271 } from "@openzeppelin-contracts-5/interfaces/IERC1271.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ECDSA } from "@openzeppelin-contracts-5/utils/cryptography/ECDSA.sol";

import { Action, Delegation } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { delegationDigest } from "../utils/DelegationDigest.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract OwnerKeyWallet is IERC1271 {
    address internal immutable OWNER;

    constructor(address owner) {
        OWNER = owner;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4 magic_) {
        (address recovered,,) = ECDSA.tryRecover(hash, signature);
        magic_ = recovered == OWNER ? IERC1271.isValidSignature.selector : bytes4(0);
    }
}

contract UniPoolPairDelegationSignerBindingTest is UniPoolPairFillFixture {
    uint256 internal constant OWNER_PK = 0x0A11CE5;
    uint256 internal constant LP_AMOUNT = 1000e18;
    uint256 internal constant NONCE = 7;

    address internal eoa;
    address internal wallet;
    address internal submitter = address(0x5B17);
    IERC20 internal lpToken;

    function setUp() public override {
        super.setUp();
        eoa = vm.addr(OWNER_PK);
        wallet = address(new OwnerKeyWallet(eoa));
        lpToken = lpOf(address(pair));
        vm.startPrank(lp);
        lpToken.transfer(eoa, LP_AMOUNT);
        lpToken.transfer(wallet, LP_AMOUNT);
        vm.stopPrank();
    }

    function test_executeFor_aDelegationSignedForTheEoa_doesNotRunForAWalletOfTheSameKey() public {
        Delegation memory d = _burnDelegation();
        bytes memory sig = _signFor(eoa, d);

        vm.prank(submitter);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(wallet, d, sig);
        assertEq(lpToken.balanceOf(wallet), LP_AMOUNT, "the wallet keeps its LP");
        assertFalse(_nonceUsed(wallet), "the wallet's nonce is unused");

        vm.prank(submitter);
        pair.executeFor(eoa, d, sig);
        assertEq(lpToken.balanceOf(eoa), 0, "the delegation runs for the account it was signed for");
        assertEq(lpToken.balanceOf(wallet), LP_AMOUNT, "and only for that account");
    }

    function test_executeFor_aDelegationSignedForAWallet_doesNotRunForTheEoaOfTheSameKey() public {
        Delegation memory d = _burnDelegation();
        bytes memory sig = _signFor(wallet, d);

        vm.prank(submitter);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(eoa, d, sig);
        assertEq(lpToken.balanceOf(eoa), LP_AMOUNT, "the EOA keeps its LP");
        assertFalse(_nonceUsed(eoa), "the EOA's nonce is unused");

        vm.prank(submitter);
        pair.executeFor(wallet, d, sig);
        assertEq(lpToken.balanceOf(wallet), 0, "the delegation runs for the wallet it was signed for");
        assertEq(lpToken.balanceOf(eoa), LP_AMOUNT, "and only for that wallet");
    }

    function _burnDelegation() internal view returns (Delegation memory d_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.BURN), data: abi.encode(LP_AMOUNT, address(0)) });
        d_ = Delegation({
            actions: actions,
            executor: address(0),
            nonce: NONCE,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
    }

    function _signFor(address account, Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, delegationDigest(address(pair), account, d));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _nonceUsed(address account) internal view returns (bool used_) {
        used_ = IUniPoolPair(address(pair)).getNonceBitmap(account, NONCE >> 8) & (1 << (NONCE & 0xff)) != 0;
    }
}
