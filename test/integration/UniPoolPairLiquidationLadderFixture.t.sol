// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    PairToken
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

abstract contract UniPoolPairLiquidationLadderFixture is UniPoolPairFillFixture {
    uint128 internal constant DUST_LOAN = 2e15;
    uint32 internal constant HOT_RATE_BPS = 100_000;

    address internal stranger = address(0x5717A9);

    function setUp() public virtual override {
        super.setUp();
        token0.mint(borrower, 100_000_000e18);
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _setRates(uint32 baseBps) internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: _view(), isToken0: true });
        tokens[1] = PairToken({ pair: _view(), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _firstBorrowableTick(bool isToken0) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 multiplier = isToken0 ? _view().getInterestMultiplier0() : _view().getInterestMultiplier1();
        tick_ = _view().calcTickAtPrice(price, multiplier, _view().previewYieldAccumulator(isToken0), true)
            + _view().getTickBuffer() + 1;
    }

    function _borrowAt(bool isToken0, uint128 amount, int24 tick) internal returns (LoanId loanId_) {
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
    }

    function _seedLadder(bool isToken0, uint256 n) internal returns (int24 first_) {
        first_ = _firstBorrowableTick(isToken0);
        for (uint256 i; i < n; ++i) {
            _borrowAt(isToken0, DUST_LOAN, first_ + int24(int256(i)));
        }
    }

    function _seedDueLadders(uint256 perSide, uint256 age) internal {
        _setRates(HOT_RATE_BPS);
        _seedLadder(true, perSide);
        _seedLadder(false, perSide);
        vm.warp(vm.getBlockTimestamp() + age);
        pair.updateState();
    }

    function _liveLoans() internal view returns (uint256 live0_, uint256 live1_) {
        (live0_, live1_) = LiveLoans.count(_view());
    }

    function _dueTicks() internal returns (uint256 due0_, uint256 due1_) {
        uint256 snap = vm.snapshotState();
        LiquidationResult memory r = pair.liquidate(type(uint256).max);
        (due0_, due1_) = (r.liquidatedTicks0, r.liquidatedTicks1);
        vm.revertToState(snap);
    }
}
