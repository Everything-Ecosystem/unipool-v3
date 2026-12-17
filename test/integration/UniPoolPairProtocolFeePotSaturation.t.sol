// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { stdError } from "forge-std/StdError.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanParams,
    PairToken,
    ProjectedSide,
    SwapFlowData,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { ProtocolFeePotHarness, deployProtocolFeePotHarness } from "../harness/ProtocolFeePotHarness.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairProtocolFeePotSaturationTest is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    uint256 internal constant MAX_YEARS = 40;
    uint128 internal constant WALL = 20e18;

    address internal supplier = address(0x5099);
    int24 internal wallTick;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployProtocolFeePotHarness()));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _h() internal view returns (ProtocolFeePotHarness h_) {
        h_ = ProtocolFeePotHarness(address(pair));
    }

    function _token(bool isToken0) internal view returns (MockERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _realized(bool isToken0) internal view returns (uint256 realized_) {
        realized_ = _p().getRealizedFeeReserve(isToken0);
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _p();
    }

    function _targets(bool isToken0) internal view returns (PairToken[] memory targets_) {
        targets_ = new PairToken[](1);
        targets_[0] = PairToken({ pair: _p(), isToken0: isToken0 });
    }

    function _side(bool isToken0) internal pure returns (string memory side_) {
        side_ = isToken0 ? "token0" : "token1";
    }

    function _setMaxRates(bool isToken0) internal {
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: FactoryConstants.MAX_INTEREST_RATE_BPS,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            _targets(isToken0)
        );
    }

    function _swapProtocolFee(Vm.Log[] memory logs) internal view returns (uint256 fee_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                fee_ = abi.decode(logs[i].data, (SwapFlowData)).protocolFee;
            }
        }
    }

    function _swapInto(bool intoToken0, uint128 amountIn) internal returns (uint256 out_, uint256 protocolFee_) {
        MockERC20 tin = _token(intoToken0);
        MockERC20 tout = _token(!intoToken0);
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: !intoToken0, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        protocolFee_ = _swapProtocolFee(vm.getRecordedLogs());
        out_ = tout.balanceOf(taker) - before;
    }

    function _fill(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (uint128 out_, uint128 used_) {
        MockERC20 tin = _token(!isToken0Out);
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        (out_, used_) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _lend(bool isToken0, uint256 amount) internal {
        MockERC20 asset = _token(isToken0);
        asset.mint(supplier, amount);
        vm.startPrank(supplier);
        asset.approve(address(pair), type(uint256).max);
        pair.lendAssets(isToken0, uint128(amount), address(0));
        vm.stopPrank();
    }

    function _borrowParams(bool isToken0, uint128 amount, int24 margin) internal returns (BorrowParams memory bp_) {
        _p().updateState();
        (uint256 r0, uint256 r1) = _p().getReserves();
        int24 tick = isToken0
            ? _p()
                .calcTickAtPrice(
                    (r1 * WAD) / r0, _p().getInterestMultiplier0(), _p().previewYieldAccumulator(true), true
                )
            : _p()
                .calcTickAtPrice(
                    (r0 * WAD) / r1, _p().getInterestMultiplier1(), _p().previewYieldAccumulator(false), true
                );
        bp_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: tick + _p().getTickBuffer() + margin,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        MockERC20 collateral = _token(!isToken0);
        collateral.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
    }

    function _tryBorrow(bool isToken0, uint128 amount, int24 margin) internal {
        BorrowParams memory bp = _borrowParams(isToken0, amount, margin);
        vm.prank(borrower);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch { }
    }

    function _ladderToTheCap(bool isToken0) internal {
        uint256 cap = _p().getSideCap(isToken0);
        for (uint256 j; j < 250 && _ledger(isToken0).totalBorrowed < cap; ++j) {
            uint256 left = cap - _ledger(isToken0).totalBorrowed;
            _tryBorrow(isToken0, uint128(left < 20e18 ? left : 20e18), int24(int256(6 + j)));
        }
        assertEq(_ledger(isToken0).totalBorrowed, cap, "setup: the ladder borrowed the side cap");
    }

    function _placeWall(bool feeIntoToken0) internal {
        bool isToken0Out = !feeIntoToken0;
        wallTick = isToken0Out ? _spotTick() : _spotTick() + 1;
        _place(maker, isToken0Out, WALL, wallTick, false);
    }

    function _stabilizeAsPreviewed(bool isToken0, string memory where) internal {
        ProjectedSide memory projected = _h().projectedSide(isToken0);
        (, uint256 exitBase) = _p().getEscrowPayoutBase(isToken0);
        uint128 maxAssets = _p().getMaxUnlendAssets(supplier, isToken0);
        uint128 maxShares = _p().getMaxUnlendShares(supplier, isToken0);
        pair.stabilize();
        Ledger memory l = _ledger(isToken0);
        assertEq(l.unrealizedInterestCut, projected.unrealizedInterestCut, string.concat("projected cut @", where));
        assertEq(l.interestMultiplier, projected.interestMultiplier, string.concat("projected multiplier @", where));
        (, uint256 exitBaseAfter) = _p().getEscrowPayoutBase(isToken0);
        assertEq(exitBaseAfter, exitBase, string.concat("the exit payout base preview is the commit @", where));
        assertEq(_p().getMaxUnlendAssets(supplier, isToken0), maxAssets, string.concat("max unlend assets @", where));
        assertEq(_p().getMaxUnlendShares(supplier, isToken0), maxShares, string.concat("max unlend shares @", where));
    }

    function _climb(bool isToken0, bool keepers, uint256 realized, string memory where) internal {
        for (uint256 y; _ledger(isToken0).protocolFeesAccumulated < type(uint128).max; ++y) {
            assertLt(y, MAX_YEARS, string.concat("the pot reaches its ceiling @", where));
            vm.warp(vm.getBlockTimestamp() + 365 days);
            if (keepers) _stabilizeAsPreviewed(isToken0, where);
            else pair.updateState();
            assertEq(
                _realized(isToken0),
                realized,
                string.concat("the realized fees are invariant across the accrual @", where)
            );
            _check(where);
        }
        Ledger memory l = _ledger(isToken0);
        assertEq(
            l.unrealizedInterestCut, type(uint128).max - realized, string.concat("the cut fills the rest @", where)
        );
    }

    function _assertDistributes(bool isToken0, uint256 expected, string memory where) internal {
        uint256 before = _token(isToken0).balanceOf(feeCollector);
        pair.distributeProtocolFees();
        assertEq(
            _token(isToken0).balanceOf(feeCollector) - before,
            expected,
            string.concat("the collector receives every realized fee @", where)
        );
        assertEq(_realized(isToken0), 0, string.concat("nothing realized is left behind @", where));
        _check(where);
    }

    function _parkAtTheCeiling(bool isToken0, string memory where) internal returns (uint256 realized_) {
        _swapInto(isToken0, uint128(_ledger(isToken0).pricingReserve / 7 + 13));
        _lend(isToken0, _ledger(isToken0).pricingReserve / 4);
        _ladderToTheCap(isToken0);
        _setMaxRates(isToken0);
        realized_ = _realized(isToken0);
        assertGt(realized_, 0, "setup: the side holds realized protocol fees");
        _climb(isToken0, true, realized_, where);
        assertGt(_ledger(isToken0).totalBorrowed, 0, string.concat("setup: a backlog is left parked @", where));
    }

    function _saturateWithoutKeepers(bool isToken0) internal {
        string memory where = string.concat("no keeper, ", _side(isToken0));
        for (uint256 j; j < 20 && _ledger(isToken0).totalBorrowed == 0; ++j) {
            _tryBorrow(isToken0, 10e18, int24(int256(6 + j)));
        }
        assertGt(_ledger(isToken0).totalBorrowed, 0, "setup: the loan was admitted");
        _swapInto(isToken0, uint128(_ledger(isToken0).pricingReserve / 7 + 13));
        _setMaxRates(isToken0);
        uint256 realized = _realized(isToken0);
        assertGt(realized, 0, "setup: the side holds realized protocol fees");
        _climb(isToken0, false, realized, where);
        pair.liquidate(type(uint256).max);
        Ledger memory l = _ledger(isToken0);
        assertEq(l.totalBorrowed, 0, "the liquidation cleared the debt");
        assertEq(l.unrealizedInterestCut, 0, "the phantom cut died with the debt");
        assertEq(l.protocolFeesAccumulated, realized, "the pot is written down to the realized fees, not below");
        _check(where);
        _assertDistributes(isToken0, realized, where);
    }

    function _refillSwapAtTheCeiling(bool isToken0) internal {
        string memory where = string.concat("refill swap, ", _side(isToken0));
        uint256 realized = _parkAtTheCeiling(isToken0, where);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint128 amountIn = 10e18 + 7;
        (uint128 quoted,,,) = _p().quoteAmountOut(!isToken0, amountIn);
        (uint256 out, uint256 fee) = _swapInto(isToken0, amountIn);
        assertEq(out, quoted, "the refill swap delivers its quote");
        assertGt(fee, 0, "setup: the refill swap pays a protocol fee");
        assertEq(_ledger(isToken0).protocolFeesAccumulated, type(uint128).max, "the pot stays at its ceiling");
        assertEq(_realized(isToken0), realized + fee, "the fee lands whole in the realized reserve");
        _check(where);
        _assertDistributes(isToken0, realized + fee, where);
    }

    function _fillAtTheCeiling(bool isToken0) internal {
        string memory where = string.concat("fill, ", _side(isToken0));
        uint256 realized = _parkAtTheCeiling(isToken0, where);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.stabilize();
        _placeWall(isToken0);
        bool isToken0Out = !isToken0;
        uint128 amountIn = 1e18 + 3;
        (uint128 quotedOut, uint128 quotedIn) = _p().quoteFillTick(isToken0Out, wallTick, amountIn);
        assertGt(quotedOut, 0, "setup: the wall quotes a fill");
        uint256 snap = vm.snapshotState();
        pair.distributeProtocolFees();
        uint256 potBefore = _ledger(isToken0).protocolFeesAccumulated;
        (, uint128 usedWithRoom) = _fill(isToken0Out, wallTick, amountIn);
        assertEq(usedWithRoom, quotedIn, "setup: the fill with room in the pot uses its quote");
        uint256 fee = _ledger(isToken0).protocolFeesAccumulated - potBefore;
        vm.revertToState(snap);
        assertGt(fee, 0, "setup: the fill pays a protocol fee");
        (uint128 out, uint128 used) = _fill(isToken0Out, wallTick, amountIn);
        assertEq(out, quotedOut, "the fill delivers its quote");
        assertEq(used, quotedIn, "the fill charges its quote");
        assertEq(_ledger(isToken0).protocolFeesAccumulated, type(uint128).max, "the pot stays at its ceiling");
        assertEq(_realized(isToken0), realized + fee, "the fee lands whole in the realized reserve");
        _check(where);
        _assertDistributes(isToken0, realized + fee, where);
    }

    function _borrowAtTheCeiling(bool isToken0) internal {
        string memory where = string.concat("borrow, ", _side(isToken0));
        _parkAtTheCeiling(isToken0, where);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        BorrowParams memory bp = _borrowParams(!isToken0, 1e18, 12);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.borrow(bp);
    }

    function test_accrual_saturatingThePotWithoutKeepers_keepsTheRealizedFeesForTheCollector_token0() public {
        _saturateWithoutKeepers(true);
    }

    function test_accrual_saturatingThePotWithoutKeepers_keepsTheRealizedFeesForTheCollector_token1() public {
        _saturateWithoutKeepers(false);
    }

    function test_accrual_saturatingThePotOverAParkedBacklog_keepsTheRealizedFeesDistributable_token0() public {
        uint256 realized = _parkAtTheCeiling(true, "parked, token0");
        _assertDistributes(true, realized, "parked, token0");
    }

    function test_accrual_saturatingThePotOverAParkedBacklog_keepsTheRealizedFeesDistributable_token1() public {
        uint256 realized = _parkAtTheCeiling(false, "parked, token1");
        _assertDistributes(false, realized, "parked, token1");
    }

    function test_swap_refillIntoTheSaturatedSide_deliversItsQuoteAndBooksItsProtocolFee_token0() public {
        _refillSwapAtTheCeiling(true);
    }

    function test_swap_refillIntoTheSaturatedSide_deliversItsQuoteAndBooksItsProtocolFee_token1() public {
        _refillSwapAtTheCeiling(false);
    }

    function test_fillTick_intoTheSaturatedSide_deliversItsQuoteAndBooksItsProtocolFee_token0() public {
        _fillAtTheCeiling(true);
    }

    function test_fillTick_intoTheSaturatedSide_deliversItsQuoteAndBooksItsProtocolFee_token1() public {
        _fillAtTheCeiling(false);
    }

    function test_borrow_openingFeeIntoTheSaturatedSide_isRefusedByTheParkedFence_token0() public {
        _borrowAtTheCeiling(true);
    }

    function test_borrow_openingFeeIntoTheSaturatedSide_isRefusedByTheParkedFence_token1() public {
        _borrowAtTheCeiling(false);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairProtocolFeePotSaturationMatrixTest is UniPoolPairWallSwapMatrixFixture {
    uint256 internal constant MAX_YEARS = 40;

    address internal supplier = address(0x5099);
    string internal skipped;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployProtocolFeePotHarness()));
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _token(bool isToken0) internal view returns (MockERC20Flex token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _reserve(bool isToken0) internal view returns (uint256 reserve_) {
        reserve_ = _ledger(isToken0).pricingReserve;
    }

    function _realized(bool isToken0) internal view returns (uint256 realized_) {
        realized_ = _p().getRealizedFeeReserve(isToken0);
    }

    function _targets(bool isToken0) internal view returns (PairToken[] memory targets_) {
        targets_ = new PairToken[](1);
        targets_[0] = PairToken({ pair: _p(), isToken0: isToken0 });
    }

    function _shapeOf(uint256 curve) internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: curve, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function _open(uint256 curve, bool isToken0) internal returns (string memory where_) {
        skipped = "";
        _openShape(_shapeOf(curve));
        where_ = string.concat(_shapeName(_shapeOf(curve)), isToken0 ? ", token0" : ", token1");
    }

    function _setRates(bool isToken0, uint32 baseBps, uint24 feePips) internal {
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: feePips,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            _targets(isToken0)
        );
    }

    function _lend(bool isToken0, uint256 amount) internal {
        MockERC20Flex asset = _token(isToken0);
        asset.mint(supplier, amount);
        vm.startPrank(supplier);
        asset.approve(address(pair), type(uint256).max);
        pair.lendAssets(isToken0, uint128(amount), address(0));
        vm.stopPrank();
    }

    function _tryBorrow(bool isToken0, uint256 amount, int24 margin) internal {
        BorrowParams memory bp = _borrowParams(isToken0, uint128(amount), margin);
        MockERC20Flex collateral = _token(!isToken0);
        collateral.mint(borrower, 100 * (_reserve(!isToken0) + amount));
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch { }
        vm.stopPrank();
    }

    function _ladder(bool isToken0, uint256 target) internal {
        uint256 chunk = target / 16 + 1;
        for (uint256 j; j < 120 && _ledger(isToken0).totalBorrowed < target && chunk > _unit(isToken0); ++j) {
            uint256 before = _ledger(isToken0).totalBorrowed;
            uint256 left = target - before;
            _tryBorrow(isToken0, left < chunk ? left : chunk, int24(int256(8 + j)));
            if (_ledger(isToken0).totalBorrowed == before) chunk /= 2;
        }
    }

    function _swapProtocolFee(Vm.Log[] memory logs) internal view returns (uint256 fee_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                fee_ = abi.decode(logs[i].data, (SwapFlowData)).protocolFee;
            }
        }
    }

    function swapInto(bool intoToken0, uint128 amountIn) external returns (uint256 out_, uint256 protocolFee_) {
        MockERC20Flex tin = _token(intoToken0);
        MockERC20Flex tout = _token(!intoToken0);
        tin.mint(arb, amountIn);
        uint256 before = tout.balanceOf(arb);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: !intoToken0, to: arb, callBackData: "" }));
        vm.stopPrank();
        protocolFee_ = _swapProtocolFee(vm.getRecordedLogs());
        out_ = tout.balanceOf(arb) - before;
    }

    function _stabilizeAsPreviewed(bool isToken0, bool exitParity, string memory where) internal {
        ProjectedSide memory projected = ProtocolFeePotHarness(address(pair)).projectedSide(isToken0);
        (, uint256 exitBase) = _p().getEscrowPayoutBase(isToken0);
        (uint256 previewed0, uint256 previewed1) = _p().previewMintBasis();
        pair.stabilize();
        assertEq(
            _ledger(isToken0).unrealizedInterestCut,
            projected.unrealizedInterestCut,
            string.concat("projected cut @", where)
        );
        if (!exitParity) return;
        (, uint256 exitBaseAfter) = _p().getEscrowPayoutBase(isToken0);
        assertEq(exitBaseAfter, exitBase, string.concat("the exit payout base preview is the commit @", where));
        (uint256 basis0, uint256 basis1) = _p().getMintBasis();
        assertEq(basis0, previewed0, string.concat("the token0 mint basis preview is the commit @", where));
        assertEq(basis1, previewed1, string.concat("the token1 mint basis preview is the commit @", where));
    }

    function _climb(
        bool isToken0,
        bool keepers,
        bool exitParity,
        uint256 stepSecs,
        uint256 realized,
        string memory where
    ) internal returns (bool saturated_) {
        uint256 steps = MAX_YEARS * 365 days / stepSecs;
        for (uint256 i; i < steps; ++i) {
            vm.warp(vm.getBlockTimestamp() + stepSecs);
            if (keepers) _stabilizeAsPreviewed(isToken0, exitParity, where);
            else pair.updateState();
            assertEq(
                _realized(isToken0),
                realized,
                string.concat("the realized fees are invariant across the accrual @", where)
            );
            _check(where);
            if (_ledger(isToken0).protocolFeesAccumulated == type(uint128).max) return true;
        }
    }

    function _assertDistributes(bool isToken0, uint256 expected, string memory where) internal {
        uint256 before = _token(isToken0).balanceOf(feeCollector);
        pair.distributeProtocolFees();
        assertEq(
            _token(isToken0).balanceOf(feeCollector) - before,
            expected,
            string.concat("the collector receives every realized fee @", where)
        );
        _check(where);
    }

    function _assertRefillSwap(bool isToken0, uint128 amountIn, uint256 realized, string memory where)
        internal
        returns (uint256 realized_)
    {
        realized_ = realized;
        (bool quoted, uint128 q) = _quotedOut(!isToken0, amountIn);
        (bool swapped, bytes memory ret) = address(this).call(abi.encodeCall(this.swapInto, (isToken0, amountIn)));
        assertEq(quoted, swapped, string.concat("the quote lands exactly when the refill swap does @", where));
        if (!swapped) {
            assertNotEq(keccak256(ret), keccak256(stdError.arithmeticError), string.concat("refill 0x11 @", where));
            return realized_;
        }
        (uint256 out, uint256 fee) = abi.decode(ret, (uint256, uint256));
        assertEq(out, q, string.concat("the refill swap delivers its quote @", where));
        assertGt(fee, 0, string.concat("setup: the refill swap pays a protocol fee @", where));
        assertEq(
            _ledger(isToken0).protocolFeesAccumulated, type(uint128).max, string.concat("the pot stays full @", where)
        );
        realized_ = realized + fee;
        assertEq(_realized(isToken0), realized_, string.concat("the fee lands whole in the realized reserve @", where));
        _check(where);
    }

    function _parked(uint256 curve, bool isToken0) internal returns (bool ok_) {
        string memory where = _open(curve, isToken0);
        _otherSwap(uint128(_reserve(isToken0) / 7 + 13), !isToken0);
        _lend(isToken0, _reserve(isToken0) / 4);
        _ladder(isToken0, _p().getSideCap(isToken0));
        if (_ledger(isToken0).totalBorrowed == 0) {
            skipped = "no loan admitted";
            return false;
        }
        _setRates(isToken0, FactoryConstants.MAX_INTEREST_RATE_BPS, 150_000);
        uint256 realized = _realized(isToken0);
        if (!_climb(isToken0, true, true, 365 days, realized, where)) {
            skipped = "the walk settled the debt before the pot filled";
            return false;
        }
        assertEq(
            _ledger(isToken0).unrealizedInterestCut,
            type(uint128).max - realized,
            string.concat("the cut fills only the rest @", where)
        );
        vm.warp(vm.getBlockTimestamp() + 1 days);
        realized = _assertRefillSwap(isToken0, uint128(_reserve(isToken0) / 100 + 7), realized, where);
        _assertDistributes(isToken0, realized, where);
        ok_ = true;
    }

    function _settled(uint256 curve, bool isToken0) internal returns (bool ok_) {
        string memory where = _open(curve, isToken0);
        _otherSwap(uint128(_reserve(isToken0) / 7 + 13), !isToken0);
        _tryBorrow(isToken0, _reserve(isToken0) / 50, 12);
        if (_ledger(isToken0).totalBorrowed == 0) {
            skipped = "no loan admitted";
            return false;
        }
        _setRates(isToken0, FactoryConstants.MAX_INTEREST_RATE_BPS, 150_000);
        uint256 realized = _realized(isToken0);
        if (!_climb(isToken0, false, true, 365 days, realized, where)) {
            skipped = "the pot stayed under its ceiling";
            return false;
        }
        pair.liquidate(type(uint256).max);
        assertEq(_realized(isToken0), realized, string.concat("the liquidation keeps the realized fees @", where));
        _check(where);
        if (_ledger(isToken0).totalBorrowed != 0) {
            skipped = "the walk left the debt parked";
            return false;
        }
        assertEq(_ledger(isToken0).unrealizedInterestCut, 0, string.concat("the phantom cut died @", where));
        assertEq(_ledger(isToken0).protocolFeesAccumulated, realized, string.concat("the pot keeps them @", where));
        _assertDistributes(isToken0, realized, where);
        ok_ = true;
    }

    function _census(uint256 i, bool ok, string memory name) internal view {
        console2.log(
            string.concat(
                ok ? "EXERCISED|" : "SKIPPED|",
                name,
                "|",
                _shapeName(_shapeOf(i % CURVES)),
                i < CURVES ? ", token0" : ", token1",
                ok ? "" : string.concat("|", skipped)
            )
        );
    }

    function test_accrual_saturatingThePotOverAParkedBacklog_realizedFeesSurviveAndTheRefillSwapBooksItsFee_everyCurveBothTokens()
        public
    {
        uint256 exercised;
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256 snap = vm.snapshotState();
            bool ok = _parked(i % CURVES, i < CURVES);
            _census(i, ok, "parked backlog");
            if (ok) ++exercised;
            vm.revertToState(snap);
        }
        assertEq(exercised, 18, "the pot fills over a parked backlog on every shape that admits a loan");
    }

    function test_accrual_saturatingThePotWithoutKeepers_theLiquidationLeavesTheRealizedFees_everyCurveBothTokens()
        public
    {
        uint256 exercised;
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256 snap = vm.snapshotState();
            bool ok = _settled(i % CURVES, i < CURVES);
            _census(i, ok, "no keeper");
            if (ok) ++exercised;
            vm.revertToState(snap);
        }
        assertEq(exercised, 18, "the pot fills without keepers on every shape that admits a loan");
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_accrual_realizedFeesSurviveTheCeilingAndEveryLaterFeeLandsInThem(uint256 seed) public {
        bool isToken0 = seed % 2 == 0;
        bool keepers = (seed >> 1) % 2 == 0;
        string memory where = _open((seed >> 8) % CURVES, isToken0);
        _otherSwap(uint128(_reserve(isToken0) * bound(seed >> 24, 1, 1000) / BPS + 1), !isToken0);
        if (keepers) {
            factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS, _targets(isToken0));
            _lend(isToken0, _reserve(isToken0) * bound(seed >> 40, 500, BPS) / BPS);
            _ladder(isToken0, _p().getSideCap(isToken0));
        } else {
            _tryBorrow(
                isToken0,
                _reserve(isToken0) * bound(seed >> 40, 50, 1000) / BPS,
                int24(int256(bound(seed >> 56, 8, 200)))
            );
        }
        vm.assume(_ledger(isToken0).totalBorrowed != 0);
        _setRates(
            isToken0,
            uint32(bound(seed >> 72, 50_000, FactoryConstants.MAX_INTEREST_RATE_BPS)),
            uint24(bound(seed >> 104, 1, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS))
        );
        uint256 realized = _realized(isToken0);
        bool saturated = _climb(isToken0, keepers, false, bound(seed >> 128, 30 days, 730 days), realized, where);
        assertLe(
            _ledger(isToken0).unrealizedInterestCut,
            _ledger(isToken0).protocolFeesAccumulated,
            string.concat("the cut never passes the pot @", where)
        );
        if (saturated && keepers) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            realized = _assertRefillSwap(isToken0, uint128(_reserve(isToken0) / 100 + 7), realized, where);
        }
        if (saturated && !keepers) {
            pair.liquidate(type(uint256).max);
            assertEq(_realized(isToken0), realized, string.concat("the liquidation keeps the realized fees @", where));
        }
        _assertDistributes(isToken0, realized, where);
    }
}
