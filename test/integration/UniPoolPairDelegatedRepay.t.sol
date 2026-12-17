// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { Action, BorrowMultipleParams, Delegation, LoanId, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { ApprovingWallet } from "./UniPoolPairDelegation.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairDelegatedRepayTest is Test {
    uint256 internal constant BORROWER_PK = 0xA11CE;
    uint128 internal constant LOAN = 1e19;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0x11);
    address internal borrower;
    address internal keeper = address(0x5EED);
    address internal recipient = address(0xCAFE);
    address internal mallory = address(0xBAD);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    LoanId[] internal loanIds;

    function setUp() public {
        borrower = vm.addr(BORROWER_PK);

        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        uint128 genesis0 = 2_000_000e18;
        uint128 genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));

        loanIds = _openLoans(borrower, 2);
        token0.mint(keeper, 1_000_000e18);
        vm.prank(keeper);
        token0.approve(address(pair), type(uint256).max);
        token0.mint(mallory, 1_000_000e18);
        vm.prank(mallory);
        token0.approve(address(pair), type(uint256).max);
        token0.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function test_executeFor_repay_executorClosesEveryLoanToTheRecipient() public {
        Delegation memory d = _delegation(_full(recipient, false), keeper, 7, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);
        uint256 collateral = _collateralOf(borrower);
        uint256 recipientBefore = token1.balanceOf(recipient);
        uint256 borrowerBefore = token1.balanceOf(borrower);

        vm.prank(keeper);
        pair.executeFor(borrower, d, sig);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), borrower), 0, "every loan closed");
        assertEq(token1.balanceOf(recipient) - recipientBefore, collateral, "the collateral went to the recipient");
        assertEq(token1.balanceOf(borrower), borrowerBefore, "none to the signer");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(borrower, 0), 1 << 7, "the nonce is consumed");
        _assertPoolNotShort();
    }

    function test_executeFor_repay_zeroRecipientPaysTheSigner() public {
        Delegation memory d = _delegation(_full(address(0), false), keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);
        uint256 collateral = _collateralOf(borrower);
        uint256 borrowerBefore = token1.balanceOf(borrower);

        vm.prank(keeper);
        pair.executeFor(borrower, d, sig);

        assertEq(token1.balanceOf(borrower) - borrowerBefore, collateral, "the unnamed recipient is the signer");
    }

    function test_executeFor_repay_zeroExecutorIsAnyone() public {
        Delegation memory d =
            _delegation(_full(address(0), false), address(0), 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);
        uint256 collateral = _collateralOf(borrower);
        uint256 borrowerBefore = token1.balanceOf(borrower);

        vm.prank(mallory);
        pair.executeFor(borrower, d, sig);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), borrower), 0, "anyone may submit an open one");
        assertEq(token1.balanceOf(borrower) - borrowerBefore, collateral, "the collateral went to the signer");
    }

    function test_executeFor_repay_wrongExecutor_reverts() public {
        Delegation memory d = _delegation(_full(address(0), false), keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_executeFor_repay_wrongSigner_reverts() public {
        Delegation memory d = _delegation(_full(address(0), false), keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(0xBAD, d);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_executeFor_repay_expired_reverts() public {
        Delegation memory d = _delegation(_full(address(0), false), keeper, 0, uint40(vm.getBlockTimestamp() - 1));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDeadline.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_executeFor_repay_tamperedAmount_reverts() public {
        Delegation memory d = _delegation(_full(address(0), false), keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);
        d.actions[0] = _repayAction(loanIds[1], LOAN / 2, address(0), false);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_executeFor_repay_replayedNonce_reverts() public {
        Action[] memory half = new Action[](1);
        half[0] = _repayAction(loanIds[0], LOAN / 2, address(0), false);
        Delegation memory d = _delegation(half, keeper, 11, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(keeper);
        pair.executeFor(borrower, d, sig);
        assertEq(IUniPoolPair(address(pair)).getLoan(loanIds[0]).amount, LOAN / 2, "the half close landed");

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_executeFor_repay_invalidatedNonce_reverts() public {
        Delegation memory d =
            _delegation(_full(address(0), false), keeper, 513, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(borrower);
        pair.invalidateNonces(2, 1 << 1);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(borrower, d, sig);
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), borrower), 2, "nothing closed");
    }

    function test_executeFor_repay_foreignLoanInTheBatch_revertsWhole() public {
        LoanId[] memory others = _openLoans(mallory, 1);
        Action[] memory mixed = new Action[](2);
        mixed[0] = _repayAction(loanIds[1], LOAN, address(0), false);
        mixed[1] = _repayAction(others[0], LOAN, address(0), false);
        Delegation memory d = _delegation(mixed, keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, sig);
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), borrower), 2, "the batch is atomic");
    }

    function test_executeFor_repay_selfBatch_ownerClosesDirectly() public {
        Delegation memory d = _delegation(_full(recipient, false), mallory, 999, uint40(vm.getBlockTimestamp() - 1));
        uint256 collateral = _collateralOf(borrower);

        vm.prank(borrower);
        pair.executeFor(borrower, d, "");

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), borrower), 0, "closed by the owner");
        assertEq(token1.balanceOf(recipient), collateral, "the named recipient is honoured");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(borrower, 3), 0, "an own batch consumes no nonce");
    }

    function test_executeFor_repay_emptySignature_nonOwner_reverts() public {
        Delegation memory d = _delegation(_full(address(0), false), keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, "");
    }

    function test_executeFor_repay_partialAmounts_leaveTheRemainderOpen() public {
        Action[] memory parts = new Action[](2);
        parts[0] = _repayAction(loanIds[1], LOAN / 4, address(0), false);
        parts[1] = _repayAction(loanIds[0], LOAN / 2, address(0), false);
        Delegation memory d = _delegation(parts, keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(keeper);
        pair.executeFor(borrower, d, sig);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanIds[1]).amount, LOAN - LOAN / 4, "first slice");
        assertEq(IUniPoolPair(address(pair)).getLoan(loanIds[0]).amount, LOAN - LOAN / 2, "second slice");
    }

    function test_executeFor_repay_requireCash_paysTheNonLentCollateralInCash() public {
        Delegation memory d = _delegation(_full(recipient, true), keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);
        uint256 collateral = _collateralOf(borrower);

        vm.prank(keeper);
        pair.executeFor(borrower, d, sig);

        assertEq(token1.balanceOf(recipient), collateral, "cash required, cash paid");
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), borrower), 0, "every loan closed");
    }

    function test_executeFor_repay_matchesTheSingleRepaysToTheWei() public {
        vm.warp(vm.getBlockTimestamp() + 3 days);
        uint256 borrowerBefore = token0.balanceOf(borrower);
        uint256 snap = vm.snapshotState();
        vm.startPrank(borrower);
        for (uint256 i = loanIds.length; i > 0; --i) {
            pair.repay(
                RepayParams({
                    loanId: loanIds[i - 1],
                    amount: LOAN,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
        }
        vm.stopPrank();
        uint256 singles = token1.balanceOf(borrower);
        uint256 paid = borrowerBefore - token0.balanceOf(borrower);
        vm.revertToState(snap);

        Delegation memory d = _delegation(_full(address(0), false), keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));
        bytes memory sig = _sign(BORROWER_PK, d);
        uint256 keeperBefore = token0.balanceOf(keeper);
        vm.prank(keeper);
        pair.executeFor(borrower, d, sig);

        assertGt(paid, 2 * LOAN, "interest accrued, so the parity is not trivial");
        assertEq(token1.balanceOf(borrower), singles, "the batch returns exactly what two single repays return");
        assertEq(keeperBefore - token0.balanceOf(keeper), paid, "and pulls exactly the same debt");
    }

    function test_executeFor_repay_erc1271Wallet_signsByApprovingTheDigest() public {
        ApprovingWallet wallet = new ApprovingWallet();
        LoanId[] memory walletLoans = _openLoans(address(wallet), 1);
        Action[] memory one = new Action[](1);
        one[0] = _repayAction(walletLoans[0], LOAN, address(0), false);
        Delegation memory d = _delegation(one, keeper, 0, uint40(vm.getBlockTimestamp() + 1 days));

        vm.prank(keeper);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(address(wallet), d, hex"00");

        wallet.approveHash(IUniPoolPair(address(pair)).hashDelegation(address(wallet), d));
        vm.prank(keeper);
        pair.executeFor(address(wallet), d, hex"00");

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), address(wallet)), 0, "a contract wallet can sign");
    }

    function _full(address to, bool requireCash) internal view returns (Action[] memory actions_) {
        actions_ = new Action[](loanIds.length);
        for (uint256 i; i < loanIds.length; ++i) {
            uint256 k = loanIds.length - 1 - i;
            actions_[i] = _repayAction(loanIds[k], LOAN, to, requireCash);
        }
    }

    function _repayAction(LoanId loanId, uint128 amount, address to, bool requireCash)
        internal
        view
        returns (Action memory a_)
    {
        a_ = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: to,
                    deadline: uint40(vm.getBlockTimestamp() + 1 days),
                    requireCash: requireCash,
                    callbackData: ""
                })
            )
        });
    }

    function _delegation(Action[] memory actions, address executor, uint256 nonce, uint40 deadline)
        internal
        pure
        returns (Delegation memory d_)
    {
        d_ = Delegation({ actions: actions, executor: executor, nonce: nonce, deadline: deadline, reusable: false });
    }

    function _sign(uint256 pk, Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, IUniPoolPair(address(pair)).hashDelegation(borrower, d));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _collateralOf(address who) internal view returns (uint256 collateral_) {
        LoanId[] memory owned = OwnedLoans.ids(IUniPoolPair(address(pair)), who);
        for (uint256 k; k < owned.length; ++k) {
            collateral_ += IUniPoolPair(address(pair)).getLoan(owned[k]).collateral;
        }
    }

    function _assertPoolNotShort() internal view {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        assertGe(token0.balanceOf(address(pair)), r0, "token0 short of its reserve");
        assertGe(token1.balanceOf(address(pair)), r1, "token1 short of its reserve");
    }

    function _openLoans(address who, uint256 n) internal returns (LoanId[] memory ids_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * 1e18) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 4;

        LoanParams[] memory loanParams = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            loanParams[i] = LoanParams({
                amountOut: LOAN, liquidationTick: liqTick + int16(int256(i)), maxCollateralIn: type(uint128).max
            });
        }

        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (ids_,) = pair.borrowTracked(
            BorrowMultipleParams({ isToken0: true, loanParams: loanParams, owner: who, to: who, callbackData: "" })
        );
        vm.stopPrank();
    }
}
