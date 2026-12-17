// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { BorrowParams, LiquidationResult, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairMintBasisPreviewTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    uint128 internal constant DEPOSIT0 = 10_000e18;
    address internal entrant = address(0xE47);

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _pair() internal view returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _pair().getReserves();
        int24 currentTick = _pair()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _pair().getInterestMultiplier0(), _pair().previewYieldAccumulator(true), true
            );
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount,
                liquidationTick: currentTick + _pair().getTickBuffer() + tickOffset,
                maxCollateralIn: type(uint128).max
            }),
            owner: maker,
            to: maker,
            callbackData: ""
        });
        token1.mint(maker, 5_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _makeLiquidationPending() internal returns (LoanId loanId_) {
        loanId_ = _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _swapToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        (uint256 stored0, uint256 stored1) = _pair().getReserves();
        (uint256 preview0, uint256 preview1) = _pair().previewReserves();
        assertTrue(preview0 != stored0 || preview1 != stored1, "fixture: no liquidation pending");
    }

    function _quoteStored(uint128 amount0) internal view returns (uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = _pair().getMintBasis();
        amount1_ = uint256(amount0).fullMulDiv(basis1, basis0).toUint128();
    }

    function _quotePreview(uint128 amount0) internal view returns (uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = _pair().previewMintBasis();
        amount1_ = uint256(amount0).fullMulDiv(basis1, basis0).toUint128();
    }

    function _fund(uint128 amount0, uint128 amount1) internal {
        token0.mint(entrant, amount0);
        token1.mint(entrant, amount1);
        vm.startPrank(entrant);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _mintAs(uint128 amount0, uint128 amount1) internal returns (uint256 minted_) {
        _fund(amount0, amount1);
        vm.prank(entrant);
        minted_ = pair.mint(amount0, amount1, entrant, "");
    }

    function _expectMintNotProportional(uint128 amount0, uint128 amount1) internal {
        _fund(amount0, amount1);
        vm.prank(entrant);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        pair.mint(amount0, amount1, entrant, "");
    }

    function _settleLikeTheRouter() internal {
        LiquidationResult memory res;
        do {
            res = pair.liquidate(type(uint256).max);
        } while (res.liquidatedTicks0 > 0 || res.liquidatedTicks1 > 0);
    }

    function test_previewMintBasis_equalsStoredWhenNothingPending() public view {
        (uint256 stored0, uint256 stored1) = _pair().getMintBasis();
        (uint256 preview0, uint256 preview1) = _pair().previewMintBasis();
        assertEq(preview0, stored0);
        assertEq(preview1, stored1);
    }

    function test_previewMintBasis_projectsThisBlocksAccrual() public {
        _openToken0Loan(10_000e18, 10);
        vm.warp(vm.getBlockTimestamp() + 12);

        (uint256 stored0, uint256 stored1) = _pair().getMintBasis();
        (uint256 preview0, uint256 preview1) = _pair().previewMintBasis();
        assertGt(preview0, stored0, "borrowed side accrues");
        assertEq(preview1, stored1, "idle side does not");

        pair.updateState();
        (uint256 fresh0, uint256 fresh1) = _pair().getMintBasis();
        assertEq(preview0, fresh0, "preview is the accrual's twin");
        assertEq(preview1, fresh1);
    }

    function test_mint_storedQuoteRefusedAfterAccrual_previewQuoteAccepted() public {
        _openToken0Loan(10_000e18, 10);
        vm.warp(vm.getBlockTimestamp() + 12);

        _expectMintNotProportional(DEPOSIT0, _quoteStored(DEPOSIT0));
        assertGt(_mintAs(DEPOSIT0, _quotePreview(DEPOSIT0)), 0);
    }

    function test_previewMintBasis_settlesThePendingLiquidation() public {
        LoanId loanId = _makeLiquidationPending();

        (uint256 stored0, uint256 stored1) = _pair().getMintBasis();
        (uint256 preview0, uint256 preview1) = _pair().previewMintBasis();
        assertTrue(preview0 * stored1 != preview1 * stored0, "the pending settle moves the basis ratio");

        _expectMintNotProportional(DEPOSIT0, _quoteStored(DEPOSIT0));
        assertGt(_mintAs(DEPOSIT0, _quotePreview(DEPOSIT0)), 0);
        assertFalse(_pair().getIsLoanActive(loanId), "the mint's preamble settled the loan");
    }

    function test_previewMintBasis_equalsStoredOnceSettledInBlock() public {
        _makeLiquidationPending();
        vm.warp(vm.getBlockTimestamp() + 12);

        _settleLikeTheRouter();
        (uint256 stored0, uint256 stored1) = _pair().getMintBasis();
        (uint256 preview0, uint256 preview1) = _pair().previewMintBasis();
        assertEq(preview0, stored0);
        assertEq(preview1, stored1);
        assertGt(_mintAs(DEPOSIT0, _quoteStored(DEPOSIT0)), 0);
    }
}
