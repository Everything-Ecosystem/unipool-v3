// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { BorrowParams, LoanId, OrderFilledData, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

abstract contract UniPoolPairLentWallMatrixFixture is UniPoolPairWallSwapMatrixFixture {
    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0BB);

    uint256[] internal lentIds;
    int24[] internal lentTicks;

    function _min(uint256 a, uint256 b) internal pure returns (uint256 m_) {
        m_ = a < b ? a : b;
    }

    function _lentFilledToken0(Vm.Log[] memory logs) internal view returns (uint256 filled_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (d.isLent && d.inputIsToken0) filled_ += d.filledInput;
        }
    }

    function _openLentShape(Shape memory s, uint256 burnSeed) internal {
        delete cellTicks;
        (token0, token1) = _orderedTokens(s.decimals0, s.decimals1);
        (uint128 g0, uint128 g1) = _genesis();
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = _matrixCurve(s.curve);
        if (s.fee == DYNAMIC_FEE) (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = (140_000, 23e14);
        if (s.fee == UTILIZATION_FEE) config.fees.utilizationFeeMaxPips = 90_000;
        if (s.fee == MAKER_FEE) (config.fees.makerFeeLentPips, config.fees.makerFeeNonLentPips) = (300_000, 500_000);
        int256 minBuffer = int256(factory.minTickBuffer(s.tier, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), s.tier, g0, g1, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairList());
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, _pairList());
        _leaveGenesis();
        _burnLp(burnSeed);
        _borrowFar();
    }

    function _burnLp(uint256 seed) internal {
        uint256[4] memory fractions = [uint256(0), 5000, 8000, 9500];
        uint256 level = seed % 4;
        if (level == 0) return;
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        (uint256 r0, uint256 r1) = _p().getReserves();
        for (uint256 i = level; i > 0; --i) {
            uint256 amount = held * fractions[i] / 10_000;
            vm.prank(lp);
            try pair.burn(amount, lp) {
                assertEq(
                    lpOf(address(pair)).balanceOf(lp), held - amount, "the LP burn did not burn the LP it was asked to"
                );
                (uint256 a0, uint256 a1) = _p().getReserves();
                assertTrue(a0 < r0 && a1 < r1, "the LP burn did not shrink the reserves");
                _check("after the LP burn");
                return;
            } catch (bytes memory err) {
                assertNotEq(
                    bytes4(err), IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector, "the LP burn ran after a borrow"
                );
            }
        }
        fail("no requested LP burn landed");
    }

    function _supply(uint256 seed) internal {
        uint256 room = _p().getMaxLendAssets(true);
        uint256 amount = bound(seed, 0, room / 2);
        if (amount < _unit(true)) return;
        token0.mint(theLender, amount);
        vm.startPrank(theLender);
        token0.approve(address(pair), type(uint256).max);
        try pair.lendAssets(true, uint128(amount), address(0)) { } catch { }
        vm.stopPrank();
    }

    function _lentCollateral(uint256 seed) internal {
        if (seed % 3 == 0) return;
        (, uint256 r1) = _p().getReserves();
        BorrowParams memory bp = _borrowParams(false, uint128(bound(seed >> 8, r1 / 1000, r1 / 100)), _ticksFor(0.3e18));
        (uint256 r0,) = _p().getReserves();
        token0.mint(borrower, r0);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory b) {
            LoanBook.keep(LoanBook.BOOK, address(pair), b);
            try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory b2) {
                LoanBook.keep(LoanBook.BOOK, address(pair), b2);
            } catch { }
        } catch { }
        vm.stopPrank();
    }

    function _fillClaims(uint256 seed) internal {
        if (seed % 3 == 0) return;
        (, uint256 r1) = _p().getReserves();
        _place(maker2, false, uint128(bound(seed >> 8, r1 / 2000, r1 / 200)), _spotTick() + 1, false);
        (uint256 r0,) = _p().getReserves();
        _otherSwap(uint128(bound(seed >> 16, r0 / 4000, r0 / 400)), false);
    }

    function _placeLent(uint128 amount, int24 tick) internal returns (bool ok_, uint256 id_) {
        token0.mint(bob, amount);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        try pair.placeOrder(true, tick, amount, true, address(0)) returns (uint256 id, uint128, bytes memory b) {
            OrderBook.keep(OrderBook.BOOK, address(pair), b);
            (ok_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
    }

    function _lentBook(uint256 seed) internal returns (uint256 n_) {
        delete lentIds;
        delete lentTicks;
        n_ = bound(seed, 1, 4);
        (uint128 minAmount,) = _p().getMinTokenAmounts();
        int24 tick = _spotTick() - 1;
        for (uint256 i; i < n_; ++i) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            tick -= int24(int256(1 + s % 3));
            (uint256 room, uint256 roomInRange) = _p().getAvailableLentOrder(tick, true);
            uint256 cap = _min(_min(room, roomInRange), _reserveIn(false) / 10);
            if (cap <= uint256(minAmount) * 2) continue;
            uint256 amount = bound(s >> 8, uint256(minAmount) * 2, cap);
            (bool placed, uint256 id) = _placeLent(uint128(amount), tick);
            if (!placed) continue;
            lentIds.push(id);
            lentTicks.push(tick);
            if ((s >> 128) % 2 == 0) {
                _place(maker, true, uint128(bound(s >> 136, uint256(minAmount) * 2, cap)), tick, false);
            }
        }
        n_ = lentIds.length;
    }

    function _wallsStale() internal view returns (bool stale_) {
        stale_ = lentTicks.length != 0 && _spotTick() < lentTicks[lentTicks.length - 1];
    }

    function _traverse() internal {
        if (lentTicks.length == 0) return;
        int24 lowest = lentTicks[lentTicks.length - 1];
        uint128 step = uint128(_reserveIn(true) / 400);
        _tokenIn(true).mint(arb, uint256(step) * 400);
        vm.startPrank(arb);
        _tokenIn(true).approve(address(pair), type(uint256).max);
        for (uint256 i; i < 400 && _spotTick() >= lowest; ++i) {
            try pair.swap(
                SwapParams({ amountIn: step, amountOut: 0, isToken0Out: true, to: arb, callBackData: "" }), 0
            ) { }
            catch {
                break;
            }
        }
        vm.stopPrank();
    }

    function _debt(uint256 seed) internal {
        _debtTo(seed % 3 == 0 ? bound(seed >> 8, 0, 10_000) : bound(seed >> 8, 9000, 10_000));
    }

    function _debtTo(uint256 frac) internal {
        uint256 cap = _p().getSideCap(true);
        uint256 debt = uint256(pair.ledger0().totalBorrowed);
        if (cap <= debt) return;
        uint256 target = debt + (cap - debt) * frac / 10_000;
        (, uint256 r1) = _p().getReserves();
        token1.mint(borrower, r1 * 8);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        (,,, uint16 rangeSize) = _p().getTickGrid();
        for (uint256 j; j < 40; ++j) {
            uint256 reached = pair.ledger0().totalBorrowed;
            if (reached >= target) return;
            BorrowParams memory bp =
                _borrowParams(true, 0, _ticksFor(0.05e18) + int24(int256(j)) * int24(uint24(rangeSize)));
            (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(bp.loanParams.liquidationTick, true);
            uint256 amount = _min(target - reached, _min(onTick, inRange));
            if (amount < _unit(true)) continue;
            bp.loanParams.amountOut = uint128(amount);
            vm.prank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128, bytes memory b) {
                LoanBook.keep(LoanBook.BOOK, address(pair), b);
            } catch { }
            _check("after a debt ladder borrow");
        }
    }

    function _arrangeBook(uint256 seed, bool traverse) internal {
        _supply(seed >> 8);
        _check("after the supply");
        _lentCollateral(seed >> 32);
        _check("after the lent collateral");
        _fillClaims(seed >> 64);
        _check("after the fill claims");
        _lentBook(seed >> 96);
        _check("after the lent book");
        if (traverse) _traverse();
        _check("after the traversal");
    }

    function _settle(uint256 seed, bool grow) internal {
        if (grow) _nextBlock(bound(seed >> 160, 1 days, 120 days));
        try pair.liquidate(1000) { } catch { }
        pair.stabilize();
        _check("arrangement");
    }

    function _quoteRefused(uint128 amountIn) internal view returns (bool refused_) {
        try _p().quoteAmountOut(true, amountIn) returns (uint128, uint256, uint256, uint256) { }
        catch (bytes memory e) {
            refused_ = bytes4(e) != IUniPoolPairCore.UniPoolPairInsufficientOutput.selector;
        }
    }

    function _largestSwap() internal view returns (uint128 amountIn_) {
        uint256 hi = _reserveIn(true);
        if (!_quoteRefused(uint128(hi))) return uint128(hi);
        uint256 lo = 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_quoteRefused(uint128(mid))) hi = mid;
            else lo = mid + 1;
        }
        amountIn_ = uint128(lo - 1);
    }
}
