// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, InterestParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairSettersSettleThePendingWindowTest is UniPoolPairFillFixture {
    uint256 internal constant WINDOW = 30 days;
    uint128 internal constant LOAN = 90_000e18;

    IUniPoolPair internal views;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        _openToken1Loan(borrower, LOAN, 4);
        _openToken0Loan(maker, LOAN, 4);
        vm.warp(vm.getBlockTimestamp() + WINDOW);
    }

    function _openToken0Loan(address who, uint128 amount, int16 offset) internal {
        pair.updateState();
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        int24 currentTick = views.calcTickAtPrice(
            (reserve1 * WAD) / reserve0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        );
        BorrowParams memory params = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + views.getTickBuffer() + offset,
                maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(params);
        vm.stopPrank();
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = views;
    }

    function _side(bool isToken0) internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: views, isToken0: isToken0 });
    }

    function _debt(Ledger memory l) internal pure returns (bytes memory encoded_) {
        encoded_ = abi.encode(
            l.interestMultiplier, l.totalBorrowed, l.scaledBorrow, l.supplyIndex, l.totalSupplyShares, l.frontedYield
        );
    }

    function _cut(Ledger memory l) internal pure returns (bytes memory encoded_) {
        encoded_ = abi.encode(
            l.protocolFeesAccumulated,
            l.unrealizedInterestCut,
            l.interestCutFraction,
            l.pricingReserve,
            l.reserveShares,
            l.reserveDust,
            l.reserveDustFraction
        );
    }

    function _settled() internal view returns (bytes memory encoded_) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        encoded_ =
            abi.encode(_debt(l0), _cut(l0), _debt(l1), _cut(l1), priceBuy, priceSell, views.getLastUpdateTimestamp());
    }

    function _afterAPlainSettle() internal returns (bytes memory settled_) {
        uint256 snapshot = vm.snapshotState();
        pair.updateState();
        settled_ = _settled();
        vm.revertToState(snapshot);
    }

    function _afterAPlainSettleAndASecondWindow() internal returns (Ledger memory l0_, Ledger memory l1_) {
        uint256 snapshot = vm.snapshotState();
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + WINDOW);
        pair.updateState();
        (l0_, l1_) = (pair.ledger0(), pair.ledger1());
        vm.revertToState(snapshot);
    }

    function _params(uint24 fee, uint32 base, uint32 optimal, uint32 add)
        internal
        pure
        returns (InterestParams memory params_)
    {
        params_ = InterestParams({
            protocolInterestFeePips: fee,
            optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
            interestRateBaseBps: base,
            interestRateOptimalBps: optimal,
            interestRateAddBps: add
        });
    }

    function _steeperAndDearer() internal pure returns (InterestParams memory params_) {
        params_ = _params(2 * DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS, 5000, 15_000, 60_000);
    }

    function _sameCurveNoFee() internal pure returns (InterestParams memory params_) {
        params_ = _params(
            0,
            DefaultPairConfig.INTEREST_RATE_BASE_BPS,
            DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
            DefaultPairConfig.INTEREST_RATE_ADD_BPS
        );
    }

    function test_setInterestRates_token1_aSteeperCurveAndAHigherFeeLeaveWhatAPlainSettleLeaves() public {
        bytes memory plain = _afterAPlainSettle();
        (, Ledger memory oldPath) = _afterAPlainSettleAndASecondWindow();
        assertGt(views.previewInterestMultiplier1(vm.getBlockTimestamp()), RAY, "the window accrues");

        factory.setInterestRates(_steeperAndDearer(), _side(false));

        assertEq(_settled(), plain, "the window is priced at the old curve and its cut booked at the old fee");
        assertEq(pair.ledger1().protocolInterestFeePips, 2 * DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS, "the fee");

        vm.warp(vm.getBlockTimestamp() + WINDOW);
        pair.updateState();
        Ledger memory newPath = pair.ledger1();
        assertGt(newPath.interestMultiplier, oldPath.interestMultiplier, "the next window runs on the new curve");
        assertGt(newPath.protocolFeesAccumulated, oldPath.protocolFeesAccumulated, "and books its cut at the new fee");
    }

    function test_setInterestRates_token0_aSteeperCurveAndAHigherFeeLeaveWhatAPlainSettleLeaves() public {
        bytes memory plain = _afterAPlainSettle();
        (Ledger memory oldPath,) = _afterAPlainSettleAndASecondWindow();
        assertGt(views.previewInterestMultiplier0(vm.getBlockTimestamp()), RAY, "the window accrues");

        factory.setInterestRates(_steeperAndDearer(), _side(true));

        assertEq(_settled(), plain, "the window is priced at the old curve and its cut booked at the old fee");
        assertEq(pair.ledger0().protocolInterestFeePips, 2 * DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS, "the fee");
        assertEq(
            pair.ledger1().protocolInterestFeePips, DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS, "token1 keeps its fee"
        );

        vm.warp(vm.getBlockTimestamp() + WINDOW);
        pair.updateState();
        Ledger memory newPath = pair.ledger0();
        assertGt(newPath.interestMultiplier, oldPath.interestMultiplier, "the next window runs on the new curve");
        assertGt(newPath.protocolFeesAccumulated, oldPath.protocolFeesAccumulated, "and books its cut at the new fee");
    }

    function test_setInterestRates_aFeeCutToZeroBooksTheElapsedWindowAtTheOldFeeAndNothingAfterwards() public {
        bytes memory plain = _afterAPlainSettle();
        (, Ledger memory oldPath) = _afterAPlainSettleAndASecondWindow();
        uint128 potBefore = pair.ledger1().protocolFeesAccumulated;

        factory.setInterestRates(_sameCurveNoFee(), _side(false));

        assertEq(_settled(), plain, "the elapsed window keeps the cut the old fee books");
        uint128 potAtTheChange = pair.ledger1().protocolFeesAccumulated;
        assertGt(potAtTheChange, potBefore, "the old fee took its cut of the elapsed window");

        vm.warp(vm.getBlockTimestamp() + WINDOW);
        pair.updateState();
        Ledger memory newPath = pair.ledger1();
        assertEq(newPath.protocolFeesAccumulated, potAtTheChange, "no cut is booked from the change on");
        assertEq(newPath.interestMultiplier, oldPath.interestMultiplier, "the borrowers pay the unchanged curve");
        assertLt(newPath.protocolFeesAccumulated, oldPath.protocolFeesAccumulated, "where the old fee kept cutting");
    }

    function test_setBorrowLimitBps_leavesWhatAPlainSettleLeaves() public {
        bytes memory plain = _afterAPlainSettle();
        (Ledger memory oldPath0, Ledger memory oldPath1) = _afterAPlainSettleAndASecondWindow();

        factory.setBorrowLimitBps(1000, _pairs());

        assertEq(_settled(), plain, "the window is priced at the old limit on both sides");
        assertEq(views.getBorrowLimitBps(), 1000, "the limit");

        vm.warp(vm.getBlockTimestamp() + WINDOW);
        pair.updateState();
        assertGt(pair.ledger0().interestMultiplier, oldPath0.interestMultiplier, "token0 pays the tighter limit after");
        assertGt(pair.ledger1().interestMultiplier, oldPath1.interestMultiplier, "token1 pays the tighter limit after");
    }

    function test_setPriceDecay_aShorterAndALongerWindowLeaveTheBandAPlainSettleLeaves() public {
        factory.setTickBuffer(21, _pairs());
        pair.updateState();
        _swapToken0Out(40_000e18);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY / 2);
        bytes memory plain = _afterAPlainSettle();
        (uint256 staleBuy, uint256 staleSell) = views.getPriceBand();
        uint256 snapshot = vm.snapshotState();

        factory.setPriceDecay(1, _pairs());
        (uint256 buy, uint256 sell) = views.getPriceBand();
        assertEq(_settled(), plain, "a shorter window settles the elapsed half at the old window");
        assertTrue(buy != staleBuy || sell != staleSell, "the band did advance");
        assertEq(views.getPriceDecay(), 1, "the shorter window");

        vm.revertToState(snapshot);
        factory.setPriceDecay(3600, _pairs());
        assertEq(_settled(), plain, "a longer window settles the elapsed half at the old window");
        assertEq(views.getPriceDecay(), 3600, "the longer window");
    }
}
