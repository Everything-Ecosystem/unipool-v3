// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, InterestParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairPreviewCollateralIndexInertnessTest is UniPoolPairFillFixture, BackingSurplusOracle {
    int16 internal constant WINDOW_LO = -8;
    int16 internal constant WINDOW_HI = 24;

    address internal collateralSideBorrower = address(0xB0C0);

    int24 internal anchorTick;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _setBaseRate(bool isToken0, uint32 baseRateBps) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: _v(), isToken0: isToken0 });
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

    function _token0LadderRung(int16 tickOffset) internal returns (uint256 taken_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        int24 tick = _v()
            .calcTickAtPrice((r1 * WAD) / r0, _v().getInterestMultiplier0(), _v().previewYieldAccumulator(true), true)
        + _v().getTickBuffer() + tickOffset;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, true);
        uint256 room = FixedPointMathLib.min(onTick, inRange);
        if (room < 1e18) {
            return 0;
        }
        token1.mint(collateralSideBorrower, 5_000_000e18);
        vm.startPrank(collateralSideBorrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: uint128(room), liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: collateralSideBorrower,
                to: collateralSideBorrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
        taken_ = room;
    }

    function _arm() internal {
        _setBaseRate(true, 0);
        _setBaseRate(false, 0);
        for (uint256 i; i < 4; ++i) {
            _openToken1Loan(borrower, 30_000e18, int16(int256(4 + 6 * i)));
        }
        uint256 collateralSideDebt;
        for (uint256 i; i < 6; ++i) {
            collateralSideDebt += _token0LadderRung(int16(int256(40 + 15 * i)));
        }
        assertGt(pair.ledger1().totalBorrowed, 0, "arming: the token1 side carries resting loans");
        assertGt(collateralSideDebt, 300_000e18, "arming: the collateral side carries enough debt to move its index");
        _setBaseRate(true, 20_000);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        anchorTick = _v()
            .calcTickAtPrice((r0 * WAD) / r1, _v().getInterestMultiplier1(), _v().previewYieldAccumulator(false), false);
        assertEq(_v().getInterestMultiplier1(), RAY, "arming: the token1 borrow multiplier is the frozen control");
    }

    function _token1Quotes() internal view returns (uint256[] memory quotes_) {
        uint256 span = uint256(int256(WINDOW_HI - WINDOW_LO)) + 1;
        quotes_ = new uint256[](span * 2 + 2);
        uint256 k;
        for (int16 i = WINDOW_LO; i <= WINDOW_HI; ++i) {
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(anchorTick + i, false);
            quotes_[k++] = onTick;
            quotes_[k++] = inRange;
        }
        (uint256 committed0, uint256 committed1) = _v().getReserves();
        quotes_[k++] = committed0;
        quotes_[k] = committed1;
    }

    function _sameQuotes(uint256[] memory a, uint256[] memory b) internal pure returns (bool same_) {
        if (a.length != b.length) {
            return false;
        }
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) {
                return false;
            }
        }
        same_ = true;
    }

    function _assertSolvent(string memory where) internal {
        _checkIdentity(where);
        assertGe(_X(true), 0, string.concat("token0 backing excess is negative @", where));
        assertGe(_X(false), 0, string.concat("token1 backing excess is negative @", where));
    }

    function test_previewUpdateState_token1QuoteMatchesTheCommittedQuoteWhileTheCollateralIndexLags() public {
        _arm();
        uint256 lagging = pair.ledger0().supplyIndex;

        vm.warp(vm.getBlockTimestamp() + 60 days);
        uint256[] memory projectedQuotes = _token1Quotes();
        (uint256 projectedReserve0, uint256 projectedReserve1) = _v().previewReserves();
        assertEq(pair.ledger0().supplyIndex, lagging, "the stored collateral index is not written until the door runs");

        pair.updateState();
        uint256[] memory committedQuotes = _token1Quotes();
        (uint256 committedReserve0, uint256 committedReserve1) = _v().previewReserves();

        assertGt(
            pair.ledger0().supplyIndex * 100,
            lagging * 101,
            "the projection must outrun the stored index by more than one tick, or the window is vacuous"
        );
        assertEq(projectedQuotes, committedQuotes, "the projected collateral index quotes what the written one quotes");
        assertEq(projectedReserve0, committedReserve0, "previewReserves token0 moved with the collateral projection");
        assertEq(projectedReserve1, committedReserve1, "previewReserves token1 moved with the collateral projection");
        _assertSolvent("collateral index projected");
    }

    function test_getAvailableBorrow_token1QuoteIsInertToACollateralIndexGrownPastOneTick() public {
        _arm();
        uint256[] memory atRest = _token1Quotes();
        uint256 lagging = pair.ledger0().supplyIndex;

        vm.warp(vm.getBlockTimestamp() + 60 days);
        pair.updateState();
        uint256[] memory grown = _token1Quotes();

        assertEq(_v().getInterestMultiplier1(), RAY, "the token1 borrow multiplier stayed the frozen control");
        assertGt(
            pair.ledger0().supplyIndex * 100,
            lagging * 101,
            "the collateral index must clear one tick of growth, or the window is vacuous"
        );
        assertEq(atRest, grown, "a collateral index grown past one tick moves no token1 borrow quote");
        _assertSolvent("collateral index grown");
    }

    function test_getAvailableBorrow_token1QuoteMovesWhenTheBorrowMultiplierClearsOneTick() public {
        _arm();
        uint256[] memory atRest = _token1Quotes();

        _setBaseRate(true, 0);
        _setBaseRate(false, 10_000);
        uint256 frozenCollateralIndex = pair.ledger0().supplyIndex;
        vm.warp(vm.getBlockTimestamp() + 6 days);
        pair.updateState();
        uint256[] memory grown = _token1Quotes();

        assertEq(pair.ledger0().supplyIndex, frozenCollateralIndex, "the collateral index stayed the frozen control");
        assertGt(_v().getInterestMultiplier1() * 100, RAY * 101, "the borrow multiplier must clear one tick of growth");
        assertFalse(_sameQuotes(atRest, grown), "one tick of borrow-multiplier growth DOES move the token1 quotes");
        _assertSolvent("borrow multiplier grown");
    }
}
