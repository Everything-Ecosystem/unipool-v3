// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanParams,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { LentMirrorHarness, deployLentMirrorHarness } from "../harness/LentMirrorHarness.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract LentMirrorBase is RegisteredWeightFixture {
    uint256 internal constant SLICERS = 8;

    function _slicer(uint256 i) internal pure returns (address slicer_) {
        slicer_ = address(uint160(0x5000 + i));
    }

    function _min0() internal view returns (uint256 min_) {
        (min_,) = _view().getMinTokenAmounts();
    }

    function _wallPrincipal(int24 tick) internal view returns (uint256 resting_) {
        ExecBucket memory b = _view().getExecBucket(tick, true);
        resting_ = ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor);
    }

    function _restingValue(uint256 id, int24 tick) internal view returns (uint256 resting_) {
        ExecBucket memory b = _view().getExecBucket(tick, true);
        uint256 shares = ExecMath._memberResting(
            _order(id).inputShares, _order(id).entryFactor, b.scale - _order(id).entryScale, b.remainingFactor
        );
        resting_ = shares * pair.ledger0().supplyIndex / RAY;
    }

    function _version(int24 tick) internal view returns (uint256 version_) {
        version_ = _view().getExecTickVersion(tick, true);
    }

    bytes32 internal constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
    uint256 internal constant JOINERS = 3;
    address internal borrower = address(0xB0B0);
    address internal supplier = address(0x5EED);

    struct Loan {
        LoanId id;
        uint128 amount;
    }

    function _harness() internal view returns (LentMirrorHarness harness_) {
        harness_ = LentMirrorHarness(address(pair));
    }

    function _installHarness() internal {
        address beacon = address(uint160(uint256(vm.load(address(pair), BEACON_SLOT))));
        vm.etch(UpgradeableBeacon(beacon).implementation(), address(deployLentMirrorHarness()).code);
    }

    function _joiner(uint256 i) internal pure returns (address joiner_) {
        joiner_ = address(uint160(0x7000 + i));
    }

    function _unit() internal view returns (uint256 unit_) {
        unit_ = 10 ** token0.decimals();
    }

    function _openBorrowing() internal {
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setBorrowLimitBps(10_000);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        uint256 supply = 100_000 * _unit();
        token0.mint(supplier, supply);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, uint128(supply), supplier);
        vm.stopPrank();
    }

    function _hotRates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 1,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _seasonTo(uint256 target) internal {
        _openBorrowing();
        _hotRates();
        Loan memory loan = _borrow();
        for (uint256 i; i < 4000; ++i) {
            if (pair.ledger0().supplyIndex >= target) break;
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
        }
        _repay(loan);
        assertGe(pair.ledger0().supplyIndex, target, "the index did not reach the target by real accrual");
        assertEq(pair.ledger0().totalBorrowed, 0, "the loan is not fully repaid");
    }

    function _borrow() internal returns (Loan memory loan_) {
        pair.updateState();
        int24 liqTick = _view()
            .calcTickAtPrice(
                (uint256(pair.ledger1().pricingReserve) * 1e18) / pair.ledger0().pricingReserve,
                _view().getInterestMultiplier0(),
                _view().previewYieldAccumulator(true),
                true
            ) + _view().getTickBuffer() + 10;
        loan_.amount = uint128(50_000 * _unit());
        token1.mint(borrower, type(uint128).max / 4);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loan_.id,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: loan_.amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _repay(Loan memory loan) internal {
        pair.updateState();
        token0.mint(borrower, type(uint128).max / 4);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loan.id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    struct Mode {
        bool consumeWhole;
        bool growWhileResting;
        bool preUpgrade;
        bool coResident;
    }

    struct Life {
        uint256 seed;
        int24 tick;
        int24 tickV;
        uint256 idV;
        uint256 placedV;
        uint256[SLICERS + JOINERS] ids;
        address[SLICERS + JOINERS] who;
        Loan loan;
        uint256 slices;
        uint256 fills;
    }

    function _afterStep(Life memory l, string memory when) internal virtual { }

    function _onFill(uint128 quotedOut, uint128 quotedIn, uint128 out, uint128 used) internal virtual { }

    function _tryFill(Life memory l, uint128 amountIn) internal {
        if (amountIn == 0) return;
        token1.mint(taker, amountIn);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);
        bool quoted;
        uint128 quotedOut;
        uint128 quotedIn;
        try _view().quoteFillTick(true, l.tick, amountIn) returns (uint128 qOut, uint128 qIn) {
            (quoted, quotedOut, quotedIn) = (true, qOut, qIn);
        } catch { }
        vm.prank(taker);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: l.tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            l.fills++;
            if (quoted) _onFill(quotedOut, quotedIn, out, used);
        } catch { }
    }

    function _tryFillFraction(Life memory l, uint256 bps) internal {
        _tryFill(l, _costOf(_wallPrincipal(l.tick) * bps / 1e4, l.tick));
    }

    function _rand(uint256 seed, string memory tag, uint256 i) internal pure returns (uint256 rand_) {
        rand_ = uint256(keccak256(abi.encode(seed, tag, i)));
    }

    function _placeMakers(Life memory l, bool joiners) internal {
        uint256 unit = _unit();
        uint256 from = joiners ? SLICERS : 0;
        uint256 to = joiners ? SLICERS + JOINERS : SLICERS;
        for (uint256 i = from; i < to; ++i) {
            address who = joiners ? _joiner(i - SLICERS) : _slicer(i);
            uint128 amount = uint128(_bound(_rand(l.seed, "a", i), 4 * unit, (joiners ? 300 : 3000) * unit));
            token0.mint(who, amount);
            vm.startPrank(who);
            token0.approve(address(pair), type(uint256).max);
            try pair.placeOrder(true, l.tick, amount, true, address(0)) returns (
                uint256 id, uint128, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                l.who[i] = who;
                l.ids[i] = id;
            } catch { }
            vm.stopPrank();
        }
    }

    function _sliceMakers(Life memory l) internal {
        uint256 min0 = _min0();
        for (uint256 i; i < SLICERS; ++i) {
            if (l.who[i] == address(0)) continue;
            uint256 resting = _restingValue(l.ids[i], l.tick);
            if (resting <= min0 + 4) continue;
            uint256 want = _bound(_rand(l.seed, "s", i), 2, resting - min0 - 2);
            vm.prank(l.who[i]);
            try pair.cancelOrder(
                l.ids[i], want, false, address(0), OrderBook.batchOf(address(pair), l.ids[i])
            ) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                l.slices++;
                _afterStep(l, "after a slice");
            } catch { }
        }
    }

    function _life(uint256 seed, Mode memory mode) internal returns (bool done_, Life memory l) {
        l.seed = seed;
        l.tick = _spotTick() - 2;
        l.tickV = _spotTick() - 1;
        if (mode.coResident) {
            l.placedV = _bound(_rand(seed, "v", 0), 4 * _unit(), 3000 * _unit());
            l.idV = _place(makerA, uint128(l.placedV), l.tickV, true);
            l.placedV = _order(l.idV).inputAmount;
            if (mode.preUpgrade) _harness().zeroLentMirror(l.tickV);
        }
        _placeMakers(l, false);
        if (mode.preUpgrade) _harness().zeroLentMirror(l.tick);
        _afterStep(l, "after the placements");
        if (mode.growWhileResting) l.loan = _borrow();
        _tryFillFraction(l, _bound(_rand(seed, "f", 0), 300, 5000));
        if (_version(l.tick) != 0) return (false, l);
        _afterStep(l, "after the first fill");
        if (mode.growWhileResting) vm.warp(vm.getBlockTimestamp() + 45 days);
        _placeMakers(l, true);
        _afterStep(l, "after the joiners");
        if (mode.growWhileResting) {
            vm.warp(vm.getBlockTimestamp() + 45 days);
            _repay(l.loan);
        }
        _tryFillFraction(l, _bound(_rand(seed, "f", 1), 300, 4000));
        if (_version(l.tick) != 0) return (false, l);
        _afterStep(l, "after the second fill");

        _sliceMakers(l);
        _tryFillFraction(l, _bound(_rand(seed, "f", 2), 100, 3000));
        if (_version(l.tick) != 0) return (false, l);
        _afterStep(l, "after the third fill");

        if (mode.consumeWhole) {
            _tryFill(l, 2 * _costOf(_wallPrincipal(l.tick), l.tick) + 2);
            if (_version(l.tick) != 1) return (false, l);
            _afterStep(l, "after the whole consume");
        }
        for (uint256 i; i < SLICERS + JOINERS; ++i) {
            if (l.who[i] == address(0)) continue;
            vm.prank(l.who[i]);
            pair.cancelOrder(l.ids[i], 0, false, address(0));
            _afterStep(l, "after a whole exit");
        }
        done_ = true;
    }
}
