// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { Action, BorrowMultipleParams, Delegation, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairTransferLoanTest is Test {
    uint256 internal constant BORROWER_PK = 0xA11CE;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0x11);
    address internal borrower;
    address internal recipient = address(0xCAFE);
    address internal mallory = address(0xBAD);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    LoanId internal loanId;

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

        loanId = _openLoan();
    }

    function test_transferLoan_revertsWhenToIsZero() public {
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.transferLoan(loanId, address(0));
    }

    function test_transferLoan_transfersToNonZeroRecipient() public {
        vm.expectEmit();
        emit IUniPoolPairCore.LoanOwnershipTransferred(loanId, borrower, recipient);
        vm.prank(borrower);
        pair.transferLoan(loanId, recipient);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, recipient, "loan owner updated to the recipient");
    }

    function test_transferLoan_directCallByNonOwner_reverts() public {
        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.transferLoan(loanId, mallory);
    }

    function test_transferLoan_delegated_executorTransfers() public {
        Delegation memory d = _transferDelegation(recipient, mallory, 7, uint40(vm.getBlockTimestamp() + 30 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(mallory);
        pair.executeFor(borrower, d, sig);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, recipient, "the executor moved the loan");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(borrower, 0), 1 << 7, "the nonce is consumed");
    }

    function test_transferLoan_delegated_zeroExecutorToAThirdParty_reverts() public {
        Delegation memory d = _transferDelegation(recipient, address(0), 0, uint40(vm.getBlockTimestamp() + 30 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(address(0x5EED));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(borrower, d, sig);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, borrower, "an open one cannot hand the loan over");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(borrower, 0), 0, "the nonce is untouched");
    }

    function test_transferLoan_delegated_wrongExecutor_reverts() public {
        Delegation memory d = _transferDelegation(recipient, mallory, 0, uint40(vm.getBlockTimestamp() + 30 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(address(0x5EED));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_transferLoan_delegated_wrongSigner_reverts() public {
        Delegation memory d = _transferDelegation(recipient, mallory, 0, uint40(vm.getBlockTimestamp() + 30 days));
        bytes memory sig = _sign(0xBAD, d);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_transferLoan_delegated_expired_reverts() public {
        Delegation memory d = _transferDelegation(recipient, mallory, 0, uint40(vm.getBlockTimestamp() - 1));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDeadline.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_transferLoan_delegated_replayedNonce_reverts() public {
        Delegation memory d = _transferDelegation(borrower, mallory, 3, uint40(vm.getBlockTimestamp() + 30 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(mallory);
        pair.executeFor(borrower, d, sig);
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, borrower, "a self-transfer keeps the owner");

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(borrower, d, sig);
    }

    function test_transferLoan_delegated_invalidatedNonce_reverts() public {
        Delegation memory d = _transferDelegation(mallory, mallory, 300, uint40(vm.getBlockTimestamp() + 30 days));
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.expectEmit();
        emit IUniPoolPairCore.NoncesInvalidated(borrower, 1, 1 << 44);
        vm.prank(borrower);
        pair.invalidateNonces(1, 1 << 44);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(borrower, d, sig);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, borrower, "the loan stays with its owner");
    }

    function test_transferLoan_delegationSurvivesAnOwnershipCycleUnlessInvalidated() public {
        uint40 deadline = uint40(vm.getBlockTimestamp() + 30 days);
        Delegation memory d = _transferDelegation(mallory, mallory, 9, deadline);
        bytes memory sig = _sign(BORROWER_PK, d);

        vm.prank(borrower);
        pair.transferLoan(loanId, recipient);
        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(borrower, d, sig);

        vm.prank(recipient);
        pair.transferLoan(loanId, borrower);
        vm.prank(mallory);
        pair.executeFor(borrower, d, sig);
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, mallory, "a delegation is per signer, not per loan");
    }

    function _transferDelegation(address to, address executor, uint256 nonce, uint40 deadline)
        internal
        view
        returns (Delegation memory d_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(loanId, to) });
        d_ = Delegation({ actions: actions, executor: executor, nonce: nonce, deadline: deadline, reusable: false });
    }

    function _sign(uint256 pk, Delegation memory d) internal view returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, IUniPoolPair(address(pair)).hashDelegation(borrower, d));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _openLoan() internal returns (LoanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * 1e18) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 4;

        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({ amountOut: 1e19, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (LoanId[] memory loanIds,) = pair.borrowTracked(
            BorrowMultipleParams({
                isToken0: true, loanParams: loanParams, owner: borrower, to: borrower, callbackData: ""
            })
        );
        vm.stopPrank();
        return loanIds[0];
    }
}
