// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    BorrowParams,
    Delegation,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    PairToken,
    RepayParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

abstract contract UniPoolPairMoveLoanTickFixture is UniPoolPairFillFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    address internal alice = address(0xA71CE);
    address internal bob = address(0xB0B1);
    address internal carol = address(0xCA201);

    uint128 internal constant AMOUNT = 10_000e18;
    uint256 internal constant BPS = 10_000;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _only() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _v();
    }

    function _params(LoanId loanId, int24 tick) internal pure returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
    }

    function _move(address who, LoanId loanId, int24 tick) internal returns (uint128 collateral_) {
        vm.prank(who);
        collateral_ = pair.moveLoanTick(_params(loanId, tick));
    }

    function _openToken0Loan(address who, uint128 amount, int16 tickOffset)
        internal
        returns (LoanId loanId_, uint128 collateral_)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        int24 currentTick = _v()
            .calcTickAtPrice((r1 * WAD) / r0, _v().getInterestMultiplier0(), _v().previewYieldAccumulator(true), true);
        int24 liqTick = currentTick + _v().getTickBuffer() + tickOffset;
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId_, collateral_) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _token0Base() internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        int24 current = _v()
            .calcTickAtPrice((r1 * WAD) / r0, _v().getInterestMultiplier0(), _v().previewYieldAccumulator(true), true);
        tick_ = current + _v().getTickBuffer();
    }

    function _borrowToken0At(address who, int24 tick, uint128 amount) internal returns (LoanId loanId_) {
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _borrowToken1At(address who, int24 tick, uint128 amount) internal returns (LoanId loanId_) {
        token0.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _tryBorrowAt(bool isToken0, address who, int24 tick, uint128 amount)
        internal
        returns (bool ok_, LoanId loanId_)
    {
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(who, 50_000_000e18);
        vm.startPrank(who);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        ) returns (
            LoanId id, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            (ok_, loanId_) = (true, id);
        } catch { }
        vm.stopPrank();
    }

    function _tickData(bool isToken0, int24 tick) internal view returns (TickData memory data_) {
        uint232 version = _v().getTickVersion(tick, isToken0);
        data_ = isToken0 ? _v().getTickData0(tick, version) : _v().getTickData1(tick, version);
    }

    function _hotRates(bool isToken0) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _v(), isToken0: isToken0 });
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

    function _tick1(int24 tick) internal view returns (TickData memory data_) {
        data_ = _v().getTickData1(tick, _v().getTickVersion(tick, false));
    }

    function _strictTick1() internal view returns (int24 tick_) {
        (uint256 priceBuy,) = _v().getPriceBand();
        uint256 spot = pair.spotWadUp();
        tick_ = _v()
            .calcTickAtPrice(
                spot > priceBuy ? spot : priceBuy,
                _v().getInterestMultiplier1(),
                _v().previewYieldAccumulator(false),
                true
            );
    }

    function _coverage(LoanId loanId) internal view returns (uint256 required_) {
        LoanInfo memory loan = _v().getLoan(loanId);
        uint256 m = loan.isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1();
        uint256 debt = uint256(loan.scaledDebt).fullMulDivUp(m, RAY);
        uint256 price = _v().calcPriceAtTick(loan.tick, m, RAY, true);
        required_ = debt.fullMulDivUp(price * (BPS + _v().getLiquidationPenaltyBps()), WAD * BPS);
    }

    function _assertSameLoan(LoanInfo memory before, LoanInfo memory loan) internal pure {
        assertEq(loan.owner, before.owner, "owner");
        assertEq(loan.isToken0, before.isToken0, "side");
        assertEq(loan.isLent, before.isLent, "lent flag");
        assertEq(loan.amount, before.amount, "principal");
        assertEq(loan.scaledDebt, before.scaledDebt, "scaled debt");
        assertEq(loan.collateralWedge, before.collateralWedge, "opt-in remainder");
        assertEq(loan.collateralShares, before.collateralShares, "owned shares");
    }

    function _moveAction(MoveLoanTickParams memory params) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) });
    }

    function _delegation(Action[] memory actions, address executor)
        internal
        view
        returns (Delegation memory delegation_)
    {
        delegation_ = Delegation({
            actions: actions,
            executor: executor,
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _sign(uint256 key, Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _v().hashDelegation(vm.addr(key), delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _repayToken1InFull(address who, LoanId id) internal {
        _repayToken1(who, id, _v().getLoan(id).amount);
    }

    function _repayToken1(address who, LoanId id, uint128 amount) internal {
        token1.mint(who, 2 * uint256(_v().getLoan(id).amount));
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _freshBorrowRefusal(bool isToken0, int24 tick, uint128 amount) internal returns (bytes4 selector_) {
        MockERC20 collateral = isToken0 ? token1 : token0;
        uint256 snap = vm.snapshotState();
        collateral.mint(carol, 50_000_000e18);
        vm.startPrank(carol);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: carol,
                to: carol,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }
}
