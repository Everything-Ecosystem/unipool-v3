// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";

import { BorrowParams, LoanId, LoanInfo, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract FlashInsideCallbackActor is IUniPoolFlashBorrower, IUniPoolPairBorrowCallback, IUniPoolSwapCallback {
    bytes internal constant NOT_REVERTED = "not reverted";

    IUniPoolPair internal immutable PAIR;
    address internal immutable TOKEN1;

    bool internal probe;
    LoanParams internal innerLoan;
    address internal payTo;
    uint256 internal payAmount;
    address internal feeTo;
    uint256 internal feeAmount;

    uint256 public flashCallbacks;
    bytes public lendRevert;
    bytes public swapRevert;
    bytes public borrowRevert;
    bytes public flashRevert;

    constructor(IUniPoolPair pair, address token1) {
        PAIR = pair;
        TOKEN1 = token1;
    }

    function setProbe(LoanParams calldata loan) external {
        probe = true;
        innerLoan = loan;
    }

    function borrow(BorrowParams calldata params)
        external
        returns (LoanId loanId_, uint128 collateral_, bytes memory batch_)
    {
        (loanId_, collateral_, batch_) = PAIR.borrow(params);
    }

    function swap(SwapParams calldata params) external {
        PAIR.swap(params);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address loanFeeTo,
        bytes calldata
    ) external {
        (payTo, payAmount, feeTo, feeAmount) = (to, amount, loanFeeTo, loanFee);
        PAIR.flashLoan(address(token), amount + loanFee, "");
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        (payTo, payAmount, feeTo, feeAmount) = (msg.sender, amount, msg.sender, 0);
        PAIR.flashLoan(address(token), amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        ++flashCallbacks;
        if (probe) _probeGuardedDoors();
        IERC20(token).transfer(payTo, payAmount);
        if (feeAmount != 0) IERC20(token).transfer(feeTo, feeAmount);
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolPairBorrowCallback).interfaceId || id == type(IUniPoolSwapCallback).interfaceId
            || id == type(IERC165).interfaceId;
    }

    function _probeGuardedDoors() internal {
        try PAIR.lendAssets(true, 1e18, address(this)) {
            lendRevert = NOT_REVERTED;
        } catch (bytes memory err) {
            lendRevert = err;
        }
        try PAIR.swap(
            SwapParams({ amountIn: 1e18, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" })
        ) {
            swapRevert = NOT_REVERTED;
        } catch (bytes memory err) {
            swapRevert = err;
        }
        try PAIR.borrow(
            BorrowParams({
                isToken0: false, owner: address(this), to: address(this), callbackData: "", loanParams: innerLoan
            })
        ) returns (
            LoanId, uint128, bytes memory
        ) {
            borrowRevert = NOT_REVERTED;
        } catch (bytes memory err) {
            borrowRevert = err;
        }
        try PAIR.flashLoan(TOKEN1, 1, "") {
            flashRevert = NOT_REVERTED;
        } catch (bytes memory err) {
            flashRevert = err;
        }
        PAIR.invalidateNonces(0, 1);
    }
}

contract UniPoolPairFlashInsideCallbackFenceTest is UniPoolPairFillFixture {
    address internal holder = address(0x401DE5);
    address internal payer = address(0x9A7E5);
    FlashInsideCallbackActor internal actor;

    function setUp() public override {
        super.setUp();
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
        actor = new FlashInsideCallbackActor(IUniPoolPair(address(pair)), address(token1));
        token0.mint(address(actor), 5_000_000e18);
        token1.mint(address(actor), 5_000_000e18);
        vm.startPrank(address(actor));
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrow_aFlashTakenInTheCollateralCallbackReachesNoGuardedDoor() public {
        BorrowParams memory bp = _token1BorrowParams(holder, 5000e18, 6);
        actor.setProbe(_token1BorrowParams(address(actor), 1000e18, 12).loanParams);

        (, uint128 collateral,) = actor.borrow(bp);

        bytes memory guard =
            abi.encodeWithSelector(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        assertEq(actor.lendRevert(), guard, "lendAssets refuses on the borrow's held guard");
        assertEq(actor.swapRevert(), guard, "swap refuses on the borrow's held guard");
        assertEq(actor.borrowRevert(), guard, "borrow refuses on the borrow's held guard");
        assertEq(
            actor.flashRevert(),
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairFlashNested.selector),
            "a flash there is nested"
        );
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(address(actor), 0), 1, "invalidateNonces is reachable");
        assertEq(actor.flashCallbacks(), 1, "the inner flash ran once");
        assertGt(collateral, 0, "the loan is booked");
        assertEq(token1.balanceOf(holder), bp.loanParams.amountOut, "and paid out");
    }

    function test_borrow_aFlashFundedCollateralPaymentBooksThePlainBorrowsLoan() public {
        BorrowParams memory bp = _token1BorrowParams(holder, 5000e18, 6);
        uint256 snap = vm.snapshotState();

        uint256 actorBefore = token0.balanceOf(address(actor));
        (LoanId id, uint128 collateral, bytes memory batch) = actor.borrow(bp);
        uint256 actorPaid = actorBefore - token0.balanceOf(address(actor));
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(batch, id);
        uint256 pair0 = token0.balanceOf(address(pair));
        uint256 pair1 = token1.balanceOf(address(pair));
        assertEq(actor.flashCallbacks(), 1, "the collateral was paid from inside a flash");

        vm.revertToState(snap);
        token0.mint(payer, 5_000_000e18);
        vm.startPrank(payer);
        token0.approve(address(pair), type(uint256).max);
        uint256 payerBefore = token0.balanceOf(payer);
        (LoanId plainId, uint128 plainCollateral, bytes memory plainBatch) = IUniPoolPair(address(pair)).borrow(bp);
        vm.stopPrank();

        assertEq(LoanId.unwrap(id), LoanId.unwrap(plainId), "same loan id");
        assertEq(collateral, plainCollateral, "same collateral");
        assertEq(keccak256(batch), keccak256(plainBatch), "same batch record");
        assertEq(
            keccak256(abi.encode(loan)),
            keccak256(abi.encode(IUniPoolPair(address(pair)).getLoan(plainBatch, plainId))),
            "same loan"
        );
        assertEq(actorPaid, payerBefore - token0.balanceOf(payer), "same collateral plus fee paid");
        assertEq(token0.balanceOf(address(pair)), pair0, "same token0 custody");
        assertEq(token1.balanceOf(address(pair)), pair1, "same token1 custody");
        assertEq(token1.balanceOf(holder), bp.loanParams.amountOut, "same payout");
    }

    function test_swap_aFlashTakenInTheSwapCallbackReachesNoGuardedDoor() public {
        actor.setProbe(_token1BorrowParams(address(actor), 1000e18, 12).loanParams);
        uint256 before = token1.balanceOf(address(actor));

        actor.swap(
            SwapParams({ amountIn: 10_000e18, amountOut: 0, isToken0Out: false, to: address(actor), callBackData: "" })
        );

        bytes memory guard =
            abi.encodeWithSelector(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        assertEq(actor.lendRevert(), guard, "lendAssets refuses on the swap's held guard");
        assertEq(actor.swapRevert(), guard, "swap refuses on the swap's held guard");
        assertEq(actor.borrowRevert(), guard, "borrow refuses on the swap's held guard");
        assertEq(
            actor.flashRevert(),
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairFlashNested.selector),
            "a flash there is nested"
        );
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(address(actor), 0), 1, "invalidateNonces is reachable");
        assertEq(actor.flashCallbacks(), 1, "the inner flash ran once");
        assertGt(token1.balanceOf(address(actor)), before, "the swap completed");
    }
}
