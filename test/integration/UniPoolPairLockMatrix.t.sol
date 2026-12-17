// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC5267 } from "@openzeppelin-contracts-5/interfaces/IERC5267.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { BorrowParams, LoanId, MoveLoanTickParams, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolMintCallback } from "../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../../src/interfaces/IUniPoolPairLoanTransferCallback.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { GenericCalldata } from "./UniPoolPairBatchSettledPreambleAbi.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairLockMatrixTest is
    UniPoolPairFillFixture,
    IUniPoolMintCallback,
    IUniPoolSwapCallback,
    IUniPoolPairBorrowCallback,
    IUniPoolPairRepayCallback,
    IUniPoolPairLoanTransferCallback
{
    using FixedPointMathLib for uint256;

    enum Hook {
        NONE,
        MINT,
        SWAP,
        COLLATERAL,
        REPAYMENT,
        LOAN_RECEIVED
    }

    uint128 internal constant LOAN = 50_000e18;
    uint256 internal constant OPEN_DOORS = 35;
    uint256 internal constant NONCE_MASK = 0xff;

    IUniPoolPair internal views;
    string[] internal doors;
    Hook internal armed;
    uint256 internal probes;
    uint256 internal lockedDoors;
    string internal misclassified;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        string[] memory signatures = BuildArtifact.signatures(
            type(UniPoolPair).creationCode, address(new UniPoolPair(address(new UniPoolPairViews()))).code
        );
        for (uint256 i; i < signatures.length; ++i) {
            doors.push(signatures[i]);
        }
        token0.mint(address(this), 10_000_000e18);
        token1.mint(address(this), 10_000_000e18);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == type(IERC165).interfaceId || interfaceId == type(IUniPoolMintCallback).interfaceId
            || interfaceId == type(IUniPoolSwapCallback).interfaceId
            || interfaceId == type(IUniPoolPairBorrowCallback).interfaceId
            || interfaceId == type(IUniPoolPairRepayCallback).interfaceId
            || interfaceId == type(IUniPoolPairLoanTransferCallback).interfaceId;
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        _probeWhenArmed(Hook.MINT);
        IERC20(data.token0).transfer(msg.sender, data.amount0);
        IERC20(data.token1).transfer(msg.sender, data.amount1);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        _probeWhenArmed(Hook.SWAP);
        token.transfer(msg.sender, amount);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata
    ) external {
        _probeWhenArmed(Hook.COLLATERAL);
        token.transfer(to, amount);
        if (loanFee != 0) token.transfer(feeTo, loanFee);
    }

    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address to, bytes calldata) external {
        _probeWhenArmed(Hook.REPAYMENT);
        token.transfer(to, amount);
    }

    function uniPoolPairLoanTransferCallback(LoanId, address) external {
        _probeWhenArmed(Hook.LOAN_RECEIVED);
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata, address) external {
        _probeWhenArmed(Hook.LOAN_RECEIVED);
    }

    function classifyEveryDoorAndRevert() external {
        require(msg.sender == address(this), "the probe calls itself");
        uint256 locked;
        string memory wrong;
        for (uint256 i; i < doors.length; ++i) {
            vm.prank(address(factory));
            (bool ok, bytes memory ret) =
                address(pair).call(GenericCalldata.encode(doors[i], 0, address(pair), address(this)));
            bool isLocked = !ok && ret.length == 4
                && bytes4(ret) == ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector;
            if (isLocked) ++locked;
            if (isLocked == _runsUnderTheLock(bytes4(keccak256(bytes(doors[i]))))) {
                wrong = string.concat(wrong, doors[i], isLocked ? " is locked; " : " is open; ");
            }
        }
        bytes memory verdict = abi.encode(locked, wrong);
        assembly ("memory-safe") {
            revert(add(verdict, 0x20), mload(verdict))
        }
    }

    function _probeWhenArmed(Hook hook) internal {
        if (armed != hook) return;
        armed = Hook.NONE;
        ++probes;
        try this.classifyEveryDoorAndRevert() {
            misclassified = "the classification did not revert";
        } catch (bytes memory verdict) {
            (lockedDoors, misclassified) = abi.decode(verdict, (uint256, string));
        }
        pair.invalidateNonces(uint256(hook), NONCE_MASK);
    }

    function _runsUnderTheLock(bytes4 selector) internal pure returns (bool open_) {
        bytes4[35] memory open = [
            IUniPoolPairCore.DOMAIN_SEPARATOR.selector,
            IERC5267.eip712Domain.selector,
            IUniPoolPairCore.maxFlashLoan.selector,
            IUniPoolPairCore.flashFee.selector,
            IUniPoolPairCore.hashDelegation.selector,
            IUniPoolPairCore.invalidateNonces.selector,
            IUniPoolPairCore.flashLoan.selector,
            IUniPoolPairCore.initialize.selector,
            IUniPoolPairCore.announceParams.selector,
            IUniPoolPairCore.setSupplyTokens.selector,
            IUniPoolPairCore.setLPToken.selector,
            IUniPoolPairCore.setCapacityModel.selector,
            IUniPoolPairCore.setFeeCollector.selector,
            IUniPoolPairCore.setFees.selector,
            IUniPoolPairCore.setDynamicFee.selector,
            IUniPoolPairCore.setMakerFees.selector,
            IUniPoolPairCore.setUtilizationFee.selector,
            IUniPoolPairCore.setProtocolLoanFeePips.selector,
            IUniPoolPairCore.setInterestRates.selector,
            IUniPoolPairCore.setLendFactor.selector,
            IUniPoolPairCore.setBorrowLimitBps.selector,
            IUniPoolPairCore.setLendBorrowBps.selector,
            IUniPoolPairCore.setLiquidationPenaltyBps.selector,
            IUniPoolPairCore.setMaxBorrowPerTickAndRange.selector,
            IUniPoolPairCore.setTickBuffer.selector,
            IUniPoolPairCore.setTickRangeSize.selector,
            IUniPoolPairCore.setSwapPriceToleranceBps.selector,
            IUniPoolPairCore.rampAGamma.selector,
            IUniPoolPairCore.stopRampAGamma.selector,
            IUniPoolPairCore.setRepegParams.selector,
            IUniPoolPairCore.setPriceDecay.selector,
            IUniPoolPairCore.setMinTokenAmount.selector,
            IUniPoolPairCore.setLentOrderFactor.selector,
            IUniPoolPairCore.setFillTicks.selector,
            IUniPoolPairCore.setPaused.selector
        ];
        for (uint256 i; i < open.length; ++i) {
            if (open[i] == selector) return true;
        }
    }

    function _assertTheLockHeldThrough(Hook hook) internal view {
        assertEq(probes, 1, "the callback ran its probe once");
        assertEq(misclassified, "", "a door on the wrong side of the lock");
        assertEq(lockedDoors, doors.length - OPEN_DOORS, "every other door of the pair reverts on the lock");
        assertEq(views.getNonceBitmap(address(this), uint256(hook)), NONCE_MASK, "the nonce word is written meanwhile");
    }

    function _borrow() internal returns (LoanId loanId_, int24 tick_, bytes memory batch_) {
        BorrowParams memory params = _token1BorrowParams(address(this), LOAN, 4);
        tick_ = params.loanParams.liquidationTick;
        (loanId_,, batch_) = pair.borrow(params);
    }

    function test_lock_fromTheMintCallbackEveryGuardedDoorRevertsAndTheNoncesStayOpen() public {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint128 amount0 = 10_000e18;
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        armed = Hook.MINT;

        pair.mint(amount0, amount1, address(this), "");

        _assertTheLockHeldThrough(Hook.MINT);
    }

    function test_lock_fromTheSwapCallbackEveryGuardedDoorRevertsAndTheNoncesStayOpen() public {
        armed = Hook.SWAP;

        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));

        _assertTheLockHeldThrough(Hook.SWAP);
    }

    function test_lock_fromTheBorrowsCollateralCallbackEveryGuardedDoorRevertsAndTheNoncesStayOpen() public {
        armed = Hook.COLLATERAL;

        _borrow();

        _assertTheLockHeldThrough(Hook.COLLATERAL);
    }

    function test_lock_fromANewLoansOwnerCallbackEveryGuardedDoorRevertsAndTheNoncesStayOpen() public {
        armed = Hook.LOAN_RECEIVED;

        _borrow();

        _assertTheLockHeldThrough(Hook.LOAN_RECEIVED);
    }

    function test_lock_fromTheRepayCallbackEveryGuardedDoorRevertsAndTheNoncesStayOpen() public {
        (LoanId loanId,, bytes memory batch) = _borrow();
        armed = Hook.REPAYMENT;

        (bool repaid,,) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: LOAN,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            }),
            batch
        );

        assertTrue(repaid, "the loan is repaid");
        _assertTheLockHeldThrough(Hook.REPAYMENT);
    }

    function test_lock_fromAMovesCollateralCallbackEveryGuardedDoorRevertsAndTheNoncesStayOpen() public {
        (LoanId loanId, int24 tick, bytes memory batch) = _borrow();
        uint256 collateralBefore = token0.balanceOf(address(pair));
        armed = Hook.COLLATERAL;

        pair.moveLoanTick(
            MoveLoanTickParams({
                loanId: loanId, tick: tick + 5, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
            }),
            batch
        );

        assertGt(token0.balanceOf(address(pair)), collateralBefore, "the move pulled its top-up through the callback");
        _assertTheLockHeldThrough(Hook.COLLATERAL);
    }

    function test_lock_fromATransferredLoansReceiverCallbackEveryGuardedDoorRevertsAndTheNoncesStayOpen() public {
        (LoanId loanId,) = _openToken1Loan(borrower, LOAN, 4);
        bytes memory batch = LoanBook.batchOf(address(pair), loanId);
        armed = Hook.LOAN_RECEIVED;

        vm.prank(borrower);
        pair.transferLoan(loanId, address(this), batch);

        _assertTheLockHeldThrough(Hook.LOAN_RECEIVED);
    }

    function test_lock_theOpenListNamesDoorsOfThePairOnly() public view {
        uint256 listed;
        for (uint256 i; i < doors.length; ++i) {
            if (_runsUnderTheLock(bytes4(keccak256(bytes(doors[i]))))) ++listed;
        }
        assertEq(listed, OPEN_DOORS, "a listed selector the pair does not serve");
    }
}
