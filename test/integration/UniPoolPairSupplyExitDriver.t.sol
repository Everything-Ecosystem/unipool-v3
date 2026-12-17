// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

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
import { FrontingCeilingArms } from "./FrontingCeilingArms.t.sol";
import { UniPoolPairLentValueMeter } from "./UniPoolPairLentValueMeter.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

/// @title The shared state driver for the two supply-exit sizers: the lend/ladder/season helpers, on top of the
/// fronting-ceiling arm instrument every one of those suites reads its coverage from.
abstract contract UniPoolPairSupplyExitDriver is UniPoolPairLentValueMeter, FrontingCeilingArms {
    using FixedPointMathLib for uint256;

    address internal lender = address(0x1E4D);
    address internal lender2 = address(0x1E4E);

    LoanId[] internal t0Loans;

    function setUp() public virtual override {
        super.setUp();
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness) {
        return pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20) {
        return isT0 ? token0 : token1;
    }

    function _v() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    /* ─────────────────────── the state driver
    ─────────────────────── */

    function _lend0(address who, uint128 amount) internal returns (uint128 booked_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (, booked_) = pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _stabilize() internal {
        for (uint256 k; k < 12; ++k) {
            pair.updateState();
            (bool ok, bytes memory ret) =
                address(pair).call(abi.encodeWithSignature("liquidate(uint256)", uint256(400)));
            if (!ok) break;
            LiquidationResult memory res = abi.decode(ret, (LiquidationResult));
            if (res.liquidatedTicks0 == 0 && res.liquidatedTicks1 == 0) break;
        }
        pair.updateState();
    }

    function _ladderBorrowT0(address who, uint256 targetBps) internal returns (uint256 reached_) {
        token1.mint(who, 50_000_000e18);
        vm.prank(who);
        token1.approve(address(pair), type(uint256).max);
        for (uint256 j; j < 48; ++j) {
            int24 tick = _ladderTick(j);
            uint256 room = _ladderRoom(tick, targetBps);
            if (room == 0) break;
            if (room < 1e18) continue;
            reached_ += _ladderRung(who, tick, uint128(room));
        }
    }

    function _ladderTick(uint256 j) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        tick_ = _v()
            .calcTickAtPrice((r1 * WAD) / r0, _v().getInterestMultiplier0(), _v().previewYieldAccumulator(true), true)
        + _v().getTickBuffer() + int16(int256(1 + 3 * j));
    }

    function _ladderRoom(int24 tick, uint256 targetBps) internal view returns (uint256 room_) {
        Ledger memory l = pair.ledger0();
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 target = _v().getSideCap(true).fullMulDiv(targetBps, 10_000);
        if (gross >= target) return 0;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, true);
        room_ = FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), target - gross);
        if (room_ == 0) room_ = 1;
    }

    function _ladderRung(address who, int24 tick, uint128 amount) internal returns (uint256 taken_) {
        vm.prank(who);
        (LoanId id,) = pair.borrowTracked(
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
        t0Loans.push(id);
        taken_ = amount;
    }

    function _repayLadderT0(address who) internal {
        for (uint256 k = t0Loans.length; k > 0; --k) {
            _repayToken0Full(t0Loans[k - 1], who);
            t0Loans.pop();
        }
    }

    /// @dev Resets the token0 borrow rate after a seasoning helper left it hot; a hot rate makes every later ladder
    /// rung instantly liquidatable, and the cascade moves the spot out from under the tick the rung was priced at.
    function _setToken0BaseRate(uint32 baseRateBps) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: baseRateBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
    }

    function _seasonAndLend(uint128 lendAmount) internal {
        _growToken0Index(100_000e18, 365 days, 20_000);
        assertGt(pair.ledger0().supplyIndex, RAY, "setup: the token0 index is seasoned by REAL accrual");
        _lend0(lender, lendAmount);
    }
}
