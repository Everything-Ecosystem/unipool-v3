// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_D } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";
import { MockAggregator, MockPermit2 } from "./UniPoolRouter/utils/Mocks.sol";
import { Vm } from "forge-std/Vm.sol";

using OrderBook for IUniPoolPairCore;

abstract contract UniPoolPairLockReentryScenarios is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant CELLS = 126;
    uint256 internal constant DISTINCT_CELLS = 117;

    struct Cell {
        uint8 d0;
        uint8 d1;
        uint256 scale;
        uint256 size;
        uint256 raw0;
        uint256 raw1;
        bool duplicate;
    }

    struct Row {
        uint256 runs;
        uint256 rMin;
        uint256 rMinRealistic;
        uint256 maxBasisPpm;
        uint256 maxCurvePpm;
        uint256 outOfRatio;
        uint256 refused;
        uint256 flagged;
        uint256 deficits;
    }

    struct Capture {
        uint256 lock;
        uint256 held;
        uint256 deposit0;
        uint256 deposit1;
        uint256 fee0;
        uint256 fee1;
        uint256 gain0;
        uint256 gain1;
        bool stuck;
    }

    struct CaptureRow {
        uint256 runs;
        uint256 stuck;
        uint256 measured;
        uint256 minSharePpm;
        uint256 maxSharePpm;
        uint256 minOfHeldSharePpm;
        uint256 maxOfHeldSharePpm;
    }

    UniPoolRouter internal router;

    function _decimals(uint256 sel) internal pure returns (uint8 d0_, uint8 d1_) {
        uint8[9] memory a = [6, 8, 18, 6, 8, 6, 18, 8, 18];
        uint8[9] memory b = [6, 8, 18, 8, 6, 18, 6, 18, 8];
        (d0_, d1_) = (a[sel], b[sel]);
    }

    function _cell(uint256 i) internal pure returns (Cell memory c_) {
        (c_.d0, c_.d1) = _decimals(i / 14);
        uint256 pegSel = (i / 2) % 7;
        c_.size = i % 2;
        uint256 value0 = _genesisValue0(c_, pegSel);
        uint256 prec0 = 10 ** (18 - c_.d0);
        c_.raw0 = value0 / prec0 + 7;
        c_.raw1 = (c_.raw0 * prec0).fullMulDiv(WAD, c_.scale) / 10 ** (18 - c_.d1);
    }

    function _genesisValue0(Cell memory c, uint256 pegSel) internal pure returns (uint256 value0_) {
        uint256 prec1 = 10 ** (18 - c.d1);
        if (pegSel == 6) {
            c.scale = MAX_VALUE0.fullMulDiv(WAD, GATE_RAW * prec1);
            c.duplicate = c.size == 1;
            return MAX_VALUE0;
        }
        uint256[6] memory pegs = [PairConstants.MIN_PRICE_SCALE, 1e9, 1e14, 1e18, 1e22, 1e27];
        c.scale = pegs[pegSel];
        uint256 lo = FixedPointMathLib.max(
            FixedPointMathLib.max(6e16, GATE_RAW * 10 ** (18 - c.d0)), (GATE_RAW * prec1).fullMulDivUp(c.scale, WAD)
        );
        value0_ = c.size == 0 ? lo : FixedPointMathLib.min(lo * 1e6, MAX_VALUE0);
    }

    function _runMatrix(uint256 scenario) internal returns (Row memory t_) {
        vm.pauseGasMetering();
        t_.rMin = type(uint256).max;
        t_.rMinRealistic = type(uint256).max;
        for (uint256 i; i < CELLS; ++i) {
            if (_cell(i).duplicate) continue;
            uint256 snapshot = vm.snapshotState();
            this.openCell(scenario, i);
            Row memory row = scenario == 5 ? _writeOffCell(i) : this.runCell(scenario, i);
            vm.revertToStateAndDelete(snapshot);
            t_ = _merge(t_, row);
        }
        string memory tag = string.concat("S", vm.toString(scenario));
        emit log_named_uint(string.concat(tag, " runs"), t_.runs);
        emit log_named_uint(string.concat(tag, " r_min (min leftover basis, all rows)"), t_.rMin);
        emit log_named_uint(string.concat(tag, " r_min (realistic rows)"), t_.rMinRealistic);
        emit log_named_uint(string.concat(tag, " max basis ratio error (ppm)"), t_.maxBasisPpm);
        emit log_named_uint(string.concat(tag, " max curve ratio error (ppm)"), t_.maxCurvePpm);
        emit log_named_uint(string.concat(tag, " out-of-ratio leftovers"), t_.outOfRatio);
        emit log_named_uint(string.concat(tag, " refused re-entries (dead side)"), t_.refused);
        emit log_named_uint(string.concat(tag, " flagged rows"), t_.flagged);
        emit log_named_uint(string.concat(tag, " re-entries with a virtual-price deficit"), t_.deficits);
    }

    function openCell(uint256 scenario, uint256 index) external {
        Cell memory c = _cell(index);
        uint256 lpMinted = _deployPair(c.d0, c.d1, c.raw0, c.raw1);
        _assertGenesisLock(c.raw0, c.raw1, lpMinted);
        if (scenario == 4) _loanCycles();
        else if (scenario == 8) _lenderHistory();
        else if (scenario == 11) _openLoanOnEitherSide();
        else if (scenario == 13) _highAccrual();
    }

    function runCell(uint256 scenario, uint256 index) external returns (Row memory row_) {
        row_ = _runCell(scenario, _cell(index));
    }

    function dustCaptures() external returns (Capture[4] memory captures_) {
        uint256[4] memory locks = [uint256(0), 1, 10, 100];
        for (uint256 j; j < 4; ++j) {
            uint256 snapshot = vm.snapshotState();
            captures_[j] = _dustCapture(locks[j]);
            vm.revertToStateAndDelete(snapshot);
        }
    }

    function burnAllOf(address who) external returns (uint256 paid0_, uint256 paid1_, bool feeExempt_) {
        (paid0_, paid1_, feeExempt_) = _burnAll(who);
    }

    function writeOff(uint256 step) external returns (uint256 loss_) {
        uint256[5] memory shares = [uint256(500), 3000, 8000, 12_000, 16_000];
        uint256[5] memory durations = [uint256(30 days), 120 days, 180 days, 365 days, 365 days];
        bool isToken0 = step % 2 == 0;
        loss_ = _writeOff(isToken0, shares[step / 2], durations[step / 2]);
        emit log_named_decimal_uint(string.concat("S5 write-off on token", isToken0 ? "0" : "1"), loss_, 18);
    }

    function writeOffExit(uint256 index, uint256 loss) external returns (Row memory row_) {
        row_ = _writeOffExit(_cell(index), loss);
    }

    function _runCell(uint256 scenario, Cell memory c) internal returns (Row memory row_) {
        if (scenario == 2) return _driftCell(c);
        if (scenario >= 30 && scenario <= 32) return _imbalanceCell(c, scenario - 30);
        if (scenario == 6) return _lentOrderCell(c);
        if (scenario == 7) return _harvestAfterExitCell(c);
        if (scenario == 8) return _lenderCell(c);
        if (scenario == 9) return _dustHolderCell(c);
        if (scenario == 10) return _burnFeeCell(c);
        if (scenario == 11) return _openLoanAtExitCell(c);
        if (scenario == 14) return _twoCyclesCell(c);
        if (scenario == 15) return _staleCell(c);
        if (scenario == 16) return _routerCell(c);
        if (scenario == 17) return _nearEmptyCell(c);
        if (scenario == 18) return _walkedBandCell();
        if (scenario == 1) _roundTrips(50);
        else if (scenario == 12) _rampInProgress();
        bool doubled = pair.ledger0().supplyIndex >= 2 * RAY && pair.ledger1().supplyIndex >= 2 * RAY;
        row_ = _cycle(scenario, c, true);
        if (scenario == 13 && doubled) row_.flagged = 1;
    }

    function _cycle(uint256 scenario, Cell memory c, bool realistic) internal returns (Row memory row_) {
        Exit memory e = _exitEveryone();
        row_ = _afterExit(scenario, c, e, realistic);
    }

    function _afterExit(uint256 scenario, Cell memory c, Exit memory e, bool realistic)
        internal
        returns (Row memory row_)
    {
        _assertLeftover(e);
        assertTrue(e.status != OUT_OF_RATIO, "the lock slice stays in ratio");
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        bool deficit = _assertTradesAndBandRecover(e);
        _logRow(scenario, c, e, n);
        row_ = _row(e, n, realistic);
        if (deficit) row_.deficits = 1;
    }

    function _row(Exit memory e, Entry memory n, bool realistic) internal pure returns (Row memory row_) {
        row_.runs = 1;
        row_.rMin = FixedPointMathLib.min(e.leftBasis0, e.leftBasis1);
        row_.rMinRealistic = realistic ? row_.rMin : type(uint256).max;
        row_.maxBasisPpm = n.basisPpm;
        row_.maxCurvePpm = n.curvePpm;
    }

    function _merge(Row memory a, Row memory b) internal pure returns (Row memory m_) {
        m_.runs = a.runs + b.runs;
        m_.rMin = FixedPointMathLib.min(_orMax(a.rMin, a.runs), _orMax(b.rMin, b.runs));
        m_.rMinRealistic = FixedPointMathLib.min(_orMax(a.rMinRealistic, a.runs), _orMax(b.rMinRealistic, b.runs));
        m_.maxBasisPpm = FixedPointMathLib.max(a.maxBasisPpm, b.maxBasisPpm);
        m_.maxCurvePpm = FixedPointMathLib.max(a.maxCurvePpm, b.maxCurvePpm);
        m_.outOfRatio = a.outOfRatio + b.outOfRatio;
        m_.refused = a.refused + b.refused;
        m_.flagged = a.flagged + b.flagged;
        m_.deficits = a.deficits + b.deficits;
    }

    function _orMax(uint256 value, uint256 runs) internal pure returns (uint256 v_) {
        v_ = runs == 0 ? type(uint256).max : value;
    }

    function _driftCell(Cell memory c) internal returns (Row memory row_) {
        uint256[4] memory fs = [uint256(2), 10, 100, 10_000];
        bool scaleUp = c.scale < WAD;
        bool extreme = c.size == 0 && c.scale >= 1e14 && c.scale <= 1e22;
        for (uint256 j; j < fs.length; ++j) {
            if (j == 3 && !extreme) continue;
            uint256 snapshot = vm.snapshotState();
            uint256 achieved = _drift(scaleUp, fs[j]);
            emit log_named_decimal_uint(
                string.concat("S2 drift target ", vm.toString(fs[j]), " achieved"), achieved, 18
            );
            uint256 share = scaleUp ? WAD - _valueShareWad() : _valueShareWad();
            bool realistic = fs[j] <= 100 && FixedPointMathLib.max(share, WAD - share) <= 980_392_156_862_745_098;
            emit log_named_decimal_uint(
                "S2 heavy side value share at exit", FixedPointMathLib.max(share, WAD - share), 18
            );
            Exit memory e = _exitEveryone();
            uint256 appreciating = scaleUp ? e.leftBasis1 : e.leftBasis0;
            assertGe(
                appreciating * FixedPointMathLib.sqrt(achieved * WAD),
                K * share,
                "the appreciating side keeps at least K x (its value share) / sqrt f"
            );
            row_ = _merge(row_, _afterExit(2, c, e, realistic));
            vm.revertToStateAndDelete(snapshot);
        }
    }

    function _pushToShare(bool token0In, uint256 shareWad) internal returns (uint256 reachedWad_) {
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 lo;
        uint256 hi = (token0In ? r0 : r1) * 1000;
        uint256 precision = shareWad == WAD ? 1e9 : 1e4;
        for (uint256 i; i < 128 && hi - lo > hi / precision; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 probe = vm.snapshotState();
            bool ok = _swap(token0In, mid);
            uint256 share = _valueShareWad();
            bool beyond = token0In ? share > shareWad : share < WAD - shareWad;
            vm.revertToStateAndDelete(probe);
            if (ok && !beyond) lo = mid;
            else hi = mid;
        }
        if (lo > 0) assertTrue(_swap(token0In, lo), "the bisected push lands");
        uint256 s0 = _valueShareWad();
        reachedWad_ = token0In ? s0 : WAD - s0;
    }

    function _imbalanceCell(Cell memory c, uint256 level) internal returns (Row memory row_) {
        uint256[3] memory heavy = [uint256(909_090_909_090_909_090), 980_392_156_862_745_098, WAD];
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        for (uint256 j = 2 * level; j < 2 * level + 2; ++j) {
            uint256 snapshot = vm.snapshotState();
            uint256 reached = _pushToShare(j % 2 == 0, heavy[j / 2]);
            Exit memory e = _exitEveryone();
            _assertLeftover(e);
            emit log_named_decimal_uint(
                string.concat("S3 heavy side value share, leftover status ", vm.toString(e.status)), reached, 18
            );
            if (e.status == OUT_OF_RATIO) {
                assertEq(j / 2, 2, "only the band edge can leave an out-of-ratio slice");
                _assertEdgeLeftoverRefusesAProportionalEntry();
                row_.outOfRatio += 1;
            } else if (j / 2 == 2 && !_proportionalEntryPrices()) {
                row_.outOfRatio += 1;
            } else {
                Entry memory n = _reenter(newcomer, e);
                _assertNewcomerRedeemsItsDeposit(newcomer, n);
                _logRow(3, c, e, n);
                row_ = _merge(row_, _row(e, n, j / 2 < 2));
            }
            vm.revertToStateAndDelete(snapshot);
        }
    }

    function _highAccrual() internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        for (uint256 side; side < 2; ++side) {
            _setInterest(side == 0, 100_000);
            _lend(side == 0, 9000);
            for (uint256 k; k < 12; ++k) {
                if ((side == 0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex) >= 2 * RAY) break;
                for (uint256 m = 60; m < 90; m += 2) {
                    _openLoan(side == 0, m, 50_000);
                }
                vm.warp(vm.getBlockTimestamp() + 20 days);
                _repayAll(borrower);
            }
        }
        emit log_named_uint("S13 token0 supply index", pair.ledger0().supplyIndex);
        emit log_named_uint("S13 token1 supply index", pair.ledger1().supplyIndex);
        _assertNotShort();
    }

    function _writeOffCell(uint256 index) internal returns (Row memory row_) {
        for (uint256 j; j < 10; ++j) {
            uint256 snapshot = vm.snapshotState();
            uint256 loss = this.writeOff(j);
            row_ = _merge(row_, this.writeOffExit(index, loss));
            vm.revertToStateAndDelete(snapshot);
        }
    }

    function _writeOffExit(Cell memory c, uint256 loss) internal returns (Row memory row_) {
        _repayAll(borrower);
        if (!_tryLiquidateUntilStable()) {
            uint256 balance = _lpBalance(lp);
            vm.prank(lp);
            try pair.burn(balance, lp) {
                assertTrue(false, "a parked backlog fences the exit");
            } catch (bytes memory err) {
                bytes4 sel = bytes4(err);
                assertTrue(
                    sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                        || sel == IUniPoolPairCore.UniPoolPairImpairedBurn.selector,
                    "a parked backlog fences the exit, typed"
                );
            }
            emit log("S5 write-off left a parked backlog: the exit is the parked fence's, not the lock's");
            row_.outOfRatio = 1;
            return row_;
        }
        _settleBook();
        if (_status() == OUT_OF_RATIO) {
            uint256 balance = _lpBalance(lp);
            vm.prank(lp);
            try pair.burn(balance, lp) {
                assertTrue(false, "the call was expected to revert");
            } catch (bytes memory err) {
                assertEq(bytes4(err), IUniPoolPairCore.UniPoolPairImpairedBurn.selector, "the impaired exit gate");
            }
            emit log("S5 write-off left the curve out of ratio: the exit is the impaired gate's, not the lock's");
            row_.outOfRatio = 1;
            return row_;
        }
        (uint256 b0, uint256 b1) = views.getMintBasis();
        if (b0 == 0 || b1 == 0) {
            _lastExitOfADeadSide();
            row_.refused = 1;
            return row_;
        }
        uint256 parts = _burnDownToTheUint128Payout(lp);
        if (parts > 0) {
            emit log_named_uint("S5 write-off grew a claim past the uint128 burn payout: parts burned first", parts);
        }
        Exit memory e = _lastExit(lp);
        _assertLeftover(e);
        if (e.status == OUT_OF_RATIO) {
            _assertEdgeLeftoverRefusesAProportionalEntry();
            row_.outOfRatio = 1;
            return row_;
        }
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        bool deficit = _assertTradesAndBandRecover(e);
        _logRow(5, c, e, n);
        row_ = _row(e, n, loss <= 9 * WAD / 10);
        if (deficit) row_.deficits = 1;
    }

    function _burnDownToTheUint128Payout(address who) internal returns (uint256 parts_) {
        for (;;) {
            uint256 balance = _lpBalance(who);
            uint256 probe = vm.snapshotState();
            vm.prank(who);
            try pair.burn(balance, who) {
                vm.revertToStateAndDelete(probe);
                return parts_;
            } catch (bytes memory err) {
                vm.revertToStateAndDelete(probe);
                assertEq(bytes4(err), SafeCastLib.Overflow.selector, "only the uint128 payout refuses the whole exit");
            }
            (uint256 b0, uint256 b1) = views.getMintBasis();
            assertGt(FixedPointMathLib.max(b0, b1), type(uint128).max, "the refused payout is a claim past uint128");
            vm.prank(who);
            pair.burn(balance / 2, who);
            _assertNotShort();
            ++parts_;
        }
    }

    function _lentOrderCell(Cell memory c) internal returns (Row memory row_) {
        (bool placed, int24 tick) = _placeOrder(true, true, 500);
        if (!placed) {
            emit log("S6 lent placement unavailable on this cell");
            return row_;
        }
        assertTrue(_fillPart(true, tick, 3000), "a partial fill of the lent order");
        uint256 control = vm.snapshotState();
        (uint256 c0, uint256 c1) = _makerExit();
        vm.revertToStateAndDelete(control);

        Exit memory e = _exitEveryone();
        uint256 beforeEntry = vm.snapshotState();
        (uint256 a0, uint256 a1) = _makerExit();
        assertGe(a0 + 1, c0, "the maker's token0 is whole after the last LP left");
        assertGe(a1 + 1, c1, "the maker's token1 is whole after the last LP left");
        vm.revertToStateAndDelete(beforeEntry);
        row_ = _afterExit(6, c, e, true);
        (uint256 b0, uint256 b1) = _makerExit();
        assertGe(b0 + 1, c0, "the maker's token0 is whole after the re-entry");
        assertGe(b1 + 1, c1, "the maker's token1 is whole after the re-entry");
    }

    function _harvestAfterExitCell(Cell memory c) internal returns (Row memory row_) {
        (bool placed, int24 tick) = _placeOrder(false, false, 500);
        if (!placed) {
            emit log("S7 wall placement unavailable on this cell");
            return row_;
        }
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        (bool harvested, bytes4 selector) = _tryFillPart(false, tick, 10_000);
        if (!harvested) {
            assertEq(uint256(e.status), uint256(PRICED), "an unpriced leftover always harvests off-curve");
            assertEq(
                selector,
                IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector,
                "a priced lock slice refuses a fee commit it cannot carry"
            );
            (uint256 pre0, uint256 pre1) = (e.reserve0, e.reserve1);
            row_ = _afterExit(7, c, e, true);
            (uint256 b0, uint256 b1) = views.previewMintBasis();
            uint256 scale = FixedPointMathLib.max(pre0 / b0, pre1 / b1) + 1;
            _mintAs(newcomer, b0 * scale, b1 * scale);
            assertTrue(_fillPart(false, tick, 10_000), "once the pre-exit depth is back, the wall harvests");
            return row_;
        }
        _assertNotShort();
        (uint256 left0, uint256 left1) = views.getReserves();
        if (e.status != PRICED) {
            assertEq(left0, e.left0, "the harvest's LP fee stays off the token0 curve");
            assertEq(left1, e.left1, "the harvest's LP fee stays off the token1 curve");
        }
        (e.left0, e.left1) = (left0, left1);
        (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
        (e.basis0, e.basis1) = (e.leftBasis0, e.leftBasis1);
        (e.reserve0, e.reserve1) = (left0, left1);
        int256 fronted0 = views.getFrontedYield(true);
        int256 fronted1 = views.getFrontedYield(false);
        Entry memory n = _reenter(newcomer, e);
        assertEq(
            fronted0 - views.getFrontedYield(true),
            int256(n.deposit0) - int256(n.reserve0 - left0),
            "token0 deposit beyond the curve credit is booked as wedge cash"
        );
        assertEq(
            fronted1 - views.getFrontedYield(false),
            int256(n.deposit1) - int256(n.reserve1 - left1),
            "token1 deposit beyond the curve credit is booked as wedge cash"
        );
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        bool deficit = _assertTradesAndBandRecover(e);
        _logRow(7, c, e, n);
        row_ = _row(e, n, true);
        if (deficit) row_.deficits = 1;
    }

    function _lenderHistory() internal {
        _lend(true, 1000);
        _lend(false, 1000);
        (bool ok,) = _openLoan(true, 100, 500);
        if (ok) {
            vm.warp(vm.getBlockTimestamp() + 10 days);
            _repayAll(borrower);
        }
    }

    function _lenderCell(Cell memory c) internal returns (Row memory row_) {
        uint256 v0 = _lenderValue(true);
        uint256 v1 = _lenderValue(false);
        Exit memory e = _exitEveryone();
        assertEq(_lenderValue(true), v0, "the lender's token0 claim is untouched by the exit");
        assertEq(_lenderValue(false), v1, "the lender's token1 claim is untouched by the exit");
        uint256 beforeEntry = vm.snapshotState();
        assertGe(_unlendAll(true), v0, "the token0 lender unlends in full after the last LP left");
        assertGe(_unlendAll(false), v1, "the token1 lender unlends in full after the last LP left");
        vm.revertToStateAndDelete(beforeEntry);
        row_ = _afterExit(8, c, e, true);
        assertGe(_unlendAll(true), v0, "the token0 lender unlends in full after the re-entry");
        assertGe(_unlendAll(false), v1, "the token1 lender unlends in full after the re-entry");
    }

    function _dustHolderCell(Cell memory c) internal returns (Row memory row_) {
        address[3] memory sinks = [address(0xdead), address(pair), address(0xD057)];
        for (uint256 j; j < 3; ++j) {
            uint256 snapshot = vm.snapshotState();
            IERC20 lpToken = lpOf(address(pair));
            vm.prank(lp);
            lpToken.transfer(sinks[j], 1);
            Exit memory e;
            e.lock = _lock();
            e.supply = _supply();
            (e.reserve0, e.reserve1) = views.getReserves();
            (e.basis0, e.basis1) = views.getMintBasis();
            (e.index0, e.index1) = (RAY, RAY);
            (uint256 paid0, uint256 paid1, bool feeExempt) = _burnAll(lp);
            assertFalse(feeExempt, "another holder voids the exemption");
            assertGt(paid0, 0, "the exit pays token0");
            assertGt(paid1, 0, "the exit pays token1");
            assertEq(_supply(), e.lock + 1, "the lock and the dust remain");
            (e.left0, e.left1) = views.getReserves();
            (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
            e.status = _status();
            e.dLeft = _invariantD();
            assertTrue(e.status != OUT_OF_RATIO, "the dust-parked shrink lands in ratio");
            assertGe(e.left0 * e.supply, e.reserve0 * (e.lock + 1), "token0 leftover covers lock and dust");
            assertGe(e.left1 * e.supply, e.reserve1 * (e.lock + 1), "token1 leftover covers lock and dust");
            emit log_named_uint("S9 dust holder's token0 claim (raw)", e.left0 / (e.lock + 1));
            emit log_named_uint("S9 dust holder's token1 claim (raw)", e.left1 / (e.lock + 1));
            Entry memory n = _reenterAfterDust(e);
            Row memory r = _row(e, n, true);
            if (_assertTradesAndBandRecover(e)) r.deficits = 1;
            _logRow(9, c, e, n);
            row_ = _merge(row_, r);
            vm.revertToStateAndDelete(snapshot);
        }
    }

    function _reenterAfterDust(Exit memory e) internal returns (Entry memory n_) {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        (n_.deposit0, n_.deposit1) = _entryAmounts();
        n_.lpMinted = _mintAs(newcomer, n_.deposit0, n_.deposit1);
        (n_.reserve0, n_.reserve1) = views.getReserves();
        n_.d = _invariantD();
        assertEq(uint256(_status()), uint256(PRICED), "the re-entry prices the pair");
        n_.basisPpm = _ppm(e.basis0, e.basis1, basis0, basis1);
        n_.curvePpm = _ppm(e.reserve0, e.reserve1, n_.reserve0, n_.reserve1);
        assertLe(n_.basisPpm, 1e6 * 2 / basis0 + 1e6 * 2 / basis1 + 1, "the deposit ratio is the pre-exit ratio");
        _assertNotShort();
    }

    function _dustCapture(uint256 locks) internal returns (Capture memory c_) {
        c_.lock = _lock();
        (uint256 alone0, uint256 alone1) = _exitAloneWithTheLock();
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint256 supply = _supply();
        _holdDust(c_, locks, basis0, basis1, supply);
        _lastExitPaysTheFee(c_, alone0, alone1);
        _dustExitsLast(c_);
        if (c_.stuck) {
            _assertNotShort();
            return c_;
        }
        assertApproxEqAbs(
            c_.gain0,
            c_.fee0.fullMulDiv(c_.held, c_.lock + c_.held),
            2 * basis0.divUp(supply) + 4,
            "the dust takes held / (lock + held) of the last LP's token0 fee"
        );
        assertApproxEqAbs(
            c_.gain1,
            c_.fee1.fullMulDiv(c_.held, c_.lock + c_.held),
            2 * basis1.divUp(supply) + 4,
            "the dust takes held / (lock + held) of the last LP's token1 fee"
        );
        _assertNotShort();
    }

    function _exitAloneWithTheLock() internal returns (uint256 alone0_, uint256 alone1_) {
        uint256 snapshot = vm.snapshotState();
        bool aloneExempt;
        (alone0_, alone1_, aloneExempt) = _burnAll(lp);
        assertTrue(aloneExempt, "alone with the lock, the last LP exits fee-exempt");
        vm.revertToStateAndDelete(snapshot);
    }

    function _holdDust(Capture memory c, uint256 locks, uint256 basis0, uint256 basis1, uint256 supply) internal {
        if (locks == 0) {
            c.held = 1;
            IERC20 lpToken = lpOf(address(pair));
            vm.prank(lp);
            lpToken.transfer(newcomer, 1);
            return;
        }
        uint256 target = locks * c.lock;
        (c.deposit0, c.deposit1) = (target.fullMulDivUp(basis0, supply), target.fullMulDivUp(basis1, supply));
        c.held = _mintAs(newcomer, c.deposit0, c.deposit1);
        assertGe(c.held, target, "the dust holder mints its multiple of the lock");
    }

    function _lastExitPaysTheFee(Capture memory c, uint256 alone0, uint256 alone1) internal {
        (uint256 paid0, uint256 paid1, bool lastExempt) = _burnAll(lp);
        assertFalse(lastExempt, "the dust voids the last LP's exemption");
        assertGt(alone0, paid0, "the last LP pays a token0 fee");
        assertGt(alone1, paid1, "the last LP pays a token1 fee");
        (c.fee0, c.fee1) = (alone0 - paid0, alone1 - paid1);
    }

    function _dustExitsLast(Capture memory c) internal {
        uint256 back0;
        uint256 back1;
        bool dustExempt;
        try this.burnAllOf(newcomer) returns (uint256 paid0, uint256 paid1, bool feeExempt) {
            (back0, back1, dustExempt) = (paid0, paid1, feeExempt);
        } catch (bytes memory err) {
            assertEq(
                bytes4(err),
                IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector,
                "a dust exit is refused only as a burn its rounding pays nothing"
            );
            assertEq(c.held, 1, "only the one-wei holder's exit rounds to nothing");
            c.stuck = true;
            return;
        }
        assertTrue(dustExempt, "the dust holder's exit is the fee-exempt last one");
        assertEq(_supply(), c.lock, "only the lock remains");
        assertGe(back0, c.deposit0, "the dust holder gets its token0 deposit back");
        assertGe(back1, c.deposit1, "the dust holder gets its token1 deposit back");
        (c.gain0, c.gain1) = (back0 - c.deposit0, back1 - c.deposit1);
    }

    function _foldCapture(CaptureRow memory r, Capture memory c) internal pure {
        ++r.runs;
        if (c.stuck) {
            ++r.stuck;
            return;
        }
        _foldCaptureSide(r, c, c.fee0, c.gain0);
        _foldCaptureSide(r, c, c.fee1, c.gain1);
    }

    function _foldCaptureSide(CaptureRow memory r, Capture memory c, uint256 fee, uint256 gain) internal pure {
        if (fee.fullMulDiv(c.held, c.lock + c.held) < 1e6) return;
        uint256 share = gain.fullMulDiv(1e6, fee);
        uint256 ofHeldShare = gain.fullMulDiv((c.lock + c.held) * 1e6, fee * c.held);
        if (r.measured == 0) {
            (r.minSharePpm, r.minOfHeldSharePpm) = (type(uint256).max, type(uint256).max);
        }
        ++r.measured;
        r.minSharePpm = FixedPointMathLib.min(r.minSharePpm, share);
        r.maxSharePpm = FixedPointMathLib.max(r.maxSharePpm, share);
        r.minOfHeldSharePpm = FixedPointMathLib.min(r.minOfHeldSharePpm, ofHeldShare);
        r.maxOfHeldSharePpm = FixedPointMathLib.max(r.maxOfHeldSharePpm, ofHeldShare);
    }

    function _logCaptures(CaptureRow[4] memory rows) internal {
        uint256[4] memory locks = [uint256(0), 1, 10, 100];
        for (uint256 j; j < 4; ++j) {
            string memory tag =
                locks[j] == 0 ? "S9 dust of 1 wei" : string.concat("S9 dust of ", vm.toString(locks[j]), " locks");
            emit log_named_uint(string.concat(tag, ": runs"), rows[j].runs);
            emit log_named_uint(string.concat(tag, ": exits refused as paying nothing"), rows[j].stuck);
            emit log_named_uint(string.concat(tag, ": sides measured to the ppm"), rows[j].measured);
            emit log_named_uint(string.concat(tag, ": min share of the last LP's fee (ppm)"), rows[j].minSharePpm);
            emit log_named_uint(string.concat(tag, ": max share of the last LP's fee (ppm)"), rows[j].maxSharePpm);
            emit log_named_uint(
                string.concat(tag, ": min share against held / (lock + held) (ppm)"), rows[j].minOfHeldSharePpm
            );
            emit log_named_uint(
                string.concat(tag, ": max share against held / (lock + held) (ppm)"), rows[j].maxOfHeldSharePpm
            );
        }
    }

    function _burnFeeCell(Cell memory c) internal returns (Row memory row_) {
        uint24[3] memory fees = [uint24(0), 1000, 200_000];
        for (uint256 j; j < 3; ++j) {
            uint256 snapshot = vm.snapshotState();
            factory.setFees(42_500, 7500, fees[j], 0, 0, 0, 0, _pairs());
            (uint256 b0, uint256 b1) = views.previewMintBasis();
            _mintAs(trader, b0 / 3 + 1, (b0 / 3 + 1).fullMulDiv(b1, b0));
            (uint256 paid0, uint256 paid1, bool feeExempt) = _burnAll(lp);
            assertFalse(feeExempt, "a non-final burn pays the fee");
            assertGt(paid0 + paid1, 0, "the non-final burn pays");
            row_ = _merge(row_, _cycle(10, c, true));
            vm.revertToStateAndDelete(snapshot);
        }
    }

    function _openLoanOnEitherSide() internal {
        (bool ok,) = _openLoan(true, 100, 3000);
        if (!ok) _openLoan(false, 100, 3000);
    }

    function _openLoanAtExitCell(Cell memory c) internal returns (Row memory row_) {
        (uint256 open0, uint256 open1) = LiveLoans.count(views);
        if (open0 + open1 == 0) {
            emit log("S11 no loan prices on this cell");
            return row_;
        }
        uint256 balance = _lpBalance(lp);
        uint256 snapshot = vm.snapshotState();
        vm.prank(lp);
        try pair.burn(balance, lp) {
            assertEq(uint256(_status()), uint256(PRICED), "a full exit under a loan leaves a priced lock slice");
            (uint256 loans0, uint256 loans1) = LiveLoans.count(views);
            assertEq(loans0 + loans1, 1, "and the loan stays open");
            _assertNotShort();
            emit log("S11 the lock slice prices and covers the loan: the full exit is admitted");
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector
                    || sel == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector,
                "the full exit under an open loan is refused by the fence or the cap"
            );
        }
        vm.revertToStateAndDelete(snapshot);
        uint256 d = _invariantD();
        vm.prank(lp);
        try pair.burn(balance / 4, lp) {
            assertEq(uint256(_status()), uint256(PRICED), "a partial exit under a loan stays priced");
        } catch (bytes memory err) {
            assertEq(bytes4(err), IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector, "the scale fence");
            assertLt(d * 3 / 4, 2 * MIN_D, "only a genesis at the scale floor fences a quarter exit");
        }
        _assertNotShort();
        row_ = _cycle(11, c, true);
    }

    function _rampInProgress() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        (uint64 ann, uint64 gamma,,,,) = views.getCurveParams();
        factory.rampAGamma(ann * 2, gamma * 2, uint64(vm.getBlockTimestamp() + 2 days), _pairs());
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
    }

    function _twoCyclesCell(Cell memory c) internal returns (Row memory row_) {
        Exit memory first = _exitEveryone();
        _assertLeftover(first);
        _reenter(newcomer, first);
        Exit memory second = _exitEveryone();
        _assertLeftover(second);
        assertGe(second.leftBasis0 + 1, first.leftBasis0, "a second cycle erodes token0 by at most one unit");
        assertGe(second.leftBasis1 + 1, first.leftBasis1, "a second cycle erodes token1 by at most one unit");
        assertGe(second.left0 + 1, first.left0, "and the token0 curve by at most one unit");
        assertGe(second.left1 + 1, first.left1, "and the token1 curve by at most one unit");
        row_ = _afterExit(14, c, second, true);
    }

    function _staleCell(Cell memory c) internal returns (Row memory row_) {
        factory.setFees(42_500, 7500, 0, 0, 0, 0, 0, _pairs());
        factory.setSwapPriceToleranceBps(1000, _pairs());
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        uint256 market = _scale() * 12 / 10;
        (uint256 unit0, uint256 unit1) = _entryAmounts();
        uint256 snapshot = vm.snapshotState();
        uint256 lossBulk = _staleBulk(unit0, unit1, market);
        vm.revertToStateAndDelete(snapshot);
        uint256 lossSeeded = _staleSeeded(unit0, unit1, market);
        emit log(string.concat(
                "S15 dec ",
                vm.toString(c.d0),
                "/",
                vm.toString(c.d1),
                " scale ",
                vm.toString(c.scale),
                " size ",
                vm.toString(c.size),
                " | newcomer loss (bps) bulk at the stale ratio ",
                vm.toString(lossBulk),
                ", seed-rebalance-bulk ",
                vm.toString(lossSeeded)
            ));
        assertLe(lossSeeded, lossBulk, "the seeded recipe never loses more than the bulk deposit");
        assertLe(lossSeeded, 10, "the seeded recipe costs at most the seed's rebalancing fees");
        row_.runs = 1;
        row_.rMin = FixedPointMathLib.min(e.leftBasis0, e.leftBasis1);
        row_.rMinRealistic = row_.rMin;
    }

    function _deployRouter() internal {
        router = deployRouter(
            owner,
            address(factory),
            address(new MockPermit2()),
            address(new WETH9()),
            address(new MockAggregator()),
            address(0),
            address(0)
        );
    }

    function _routerCell(Cell memory c) internal returns (Row memory row_) {
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        Entry memory n = _reenterThroughRouter(e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        bool deficit = _assertTradesAndBandRecover(e);
        _logRow(16, c, e, n);
        row_ = _row(e, n, true);
        if (deficit) row_.deficits = 1;
    }

    function _reenterThroughRouter(Exit memory e) internal returns (Entry memory n_) {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        (uint256 want0, uint256 want1) = _entryAmounts();
        _give(token0, newcomer, want0);
        _give(token1, newcomer, want1 + want1 / 10);
        vm.startPrank(newcomer);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        uint256 before0 = token0.balanceOf(newcomer);
        uint256 before1 = token1.balanceOf(newcomer);
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            amountADesired: want0,
            amountBDesired: want1 + want1 / 10,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: type(uint128).max,
            vrBMaxDelta: type(uint128).max,
            to: newcomer
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(newcomer);
        LoanBook.routerExecute(router, abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY))), inputs);
        n_.deposit0 = before0 - token0.balanceOf(newcomer);
        n_.deposit1 = before1 - token1.balanceOf(newcomer);
        n_.lpMinted = _lpBalance(newcomer);
        _trackHolder(newcomer);
        assertEq(n_.deposit0, want0, "the router deposits the binding side in full");
        _checkEntry(e, n_, basis0, basis1);
    }

    function _nearEmptyCell(Cell memory c) internal returns (Row memory row_) {
        (bool placed, int24 tick) = _placeOrder(false, false, 500);
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        (uint256 r0,) = views.getReserves();
        (bool swapped, bytes4 sel) = _swapOrRevertData(true, r0 / 100 + 1);
        if (e.status != PRICED) {
            assertFalse(swapped, "an out-of-bounds leftover does not swap");
            assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector, "typed swap refusal");
        }
        if (placed) {
            (bool harvested, bytes4 selector) = _tryFillPart(false, tick, 5000);
            if (!harvested) {
                assertEq(uint256(e.status), uint256(PRICED), "an unpriced leftover always harvests off-curve");
                assertEq(
                    selector, IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector, "typed fee-commit refusal"
                );
            }
        }
        _assertOrderAndBorrowOnLeftover(e.status);
        (e.left0, e.left1) = views.getReserves();
        (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
        (e.basis0, e.basis1) = (e.leftBasis0, e.leftBasis1);
        (e.reserve0, e.reserve1) = (e.left0, e.left1);
        row_ = _afterExit(17, c, e, true);
    }

    function _walkedBandCell() internal returns (Row memory row_) {
        (row_.runs, row_.rMin, row_.rMinRealistic) = (1, type(uint256).max, type(uint256).max);
        for (uint256 i; i < 50; ++i) {
            (uint256 r0, uint256 r1) = views.getReserves();
            if (_buyRefusedOnTheWalkedBand(r0 / 20 + 1)) {
                emit log_named_uint("S18 round trip whose buy the guard refused", i);
                row_.flagged = 1;
                return row_;
            }
            assertTrue(_swap(false, r1 / 20 + 1), "token1-in leg");
            vm.warp(vm.getBlockTimestamp() + views.getPriceDecay() / 2);
        }
    }

    function _buyRefusedOnTheWalkedBand(uint256 amountIn) internal returns (bool refused_) {
        (bool ok, bytes4 selector) = _swapOrRevertData(true, amountIn);
        if (ok) return false;
        assertEq(selector, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector, "only the price guard refuses the buy");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        views.quoteAmountOut(false, uint128(amountIn));
        vm.warp(vm.getBlockTimestamp() + views.getPriceDecay());
        assertTrue(_swap(true, amountIn), "after an idle priceDecay the buy lands");
        _assertNotShort();
        refused_ = true;
    }

    function _assertOrderAndBorrowOnLeftover(uint8 status) internal {
        uint256 snapshot = vm.snapshotState();
        (, uint128 min1) = views.getMinTokenAmounts();
        _give(token1, maker, uint256(min1) * 10);
        int24 tick = _spotTickOrZero() + 3;
        vm.prank(maker);
        try pair.placeOrder(false, tick, min1 * 10, false, maker) returns (uint256, uint128, bytes memory bookBatch) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            assertEq(uint256(status), uint256(PRICED), "only a priced leftover rests a new order");
        } catch (bytes memory err) {
            if (status != PRICED) {
                assertEq(bytes4(err), CryptoSwapMath.CryptoSwapInvalidInput.selector, "unpriced leftover: typed");
            }
        }
        if (status != PRICED) {
            (bool priced, int24 tick) = _loanTick(true, 100);
            if (priced) {
                vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
                views.getAvailableBorrow(tick, true);
            }
        }
        vm.revertToStateAndDelete(snapshot);
    }

    function _spotTickOrZero() internal view returns (int24 tick_) {
        try pair.spotWad() returns (uint256 spot) {
            if (spot >= OnePercentGrid.MIN_PRICE * 2 && spot <= TickMath.MAX_PRICE / 2) {
                tick_ = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, OnePercentGrid.GRID);
            }
        } catch { }
    }

    function _logRow(uint256 scenario, Cell memory c, Exit memory e, Entry memory n) internal {
        string memory head = string.concat(
            "S",
            vm.toString(scenario),
            " dec ",
            vm.toString(c.d0),
            "/",
            vm.toString(c.d1),
            " scale ",
            vm.toString(c.scale),
            " size ",
            vm.toString(c.size)
        );
        string memory left = string.concat(
            " | left ",
            vm.toString(e.left0),
            " / ",
            vm.toString(e.left1),
            " basis ",
            vm.toString(e.leftBasis0),
            " / ",
            vm.toString(e.leftBasis1)
        );
        string memory tail = string.concat(
            " status ",
            vm.toString(e.status),
            " D/MIN_D ",
            vm.toString(e.dLeft / MIN_D),
            " ppm ",
            vm.toString(n.basisPpm),
            " / ",
            vm.toString(n.curvePpm)
        );
        emit log(string.concat(head, left, tail));
    }

    function _assertEveryCellRan(Row memory t) internal pure {
        assertEq(t.runs, DISTINCT_CELLS, "every distinct cell re-enters");
    }
}

contract UniPoolPairLockTest is UniPoolPairLockReentryScenarios {
    using FixedPointMathLib for uint256;

    function test_lockMatrix_S0_plain() public {
        Row memory t = _runMatrix(0);
        _assertEveryCellRan(t);
        assertGe(t.rMin, K, "the genesis composition keeps K raw units per side");
        assertLe(t.maxBasisPpm, 1e6 * 2 / K + 1, "ratio error within 2 / K");
    }

    function test_lockMatrix_S1_roundTripFees() public {
        Row memory t = _runMatrix(1);
        _assertEveryCellRan(t);
        assertGe(t.rMin, K, "fees only grow the reserve per LP");
    }

    function test_lockMatrix_S2_drift() public {
        Row memory t = _runMatrix(2);
        assertEq(t.runs, 3 * DISTINCT_CELLS + 27, "every drift level re-enters");
    }

    function test_lockMatrix_S3_imbalanceOneToTen() public {
        Row memory t = _runMatrix(30);
        assertEq(t.runs, 2 * DISTINCT_CELLS, "every 1:10 row re-enters, both directions");
        assertGe(t.rMinRealistic, 100, "a 1:10 exit keeps at least 100 raw units per side");
    }

    function test_lockMatrix_S3_imbalanceOneToFifty() public {
        Row memory t = _runMatrix(31);
        assertEq(t.runs, 2 * DISTINCT_CELLS, "every 1:50 row re-enters, both directions");
        assertGe(t.rMinRealistic, 100, "a 1:50 exit keeps at least 100 raw units per side");
    }

    function test_lockMatrix_S3_imbalanceAtTheBandEdge() public {
        Row memory t = _runMatrix(32);
        assertEq(t.runs + t.outOfRatio, 2 * DISTINCT_CELLS, "every band-edge row exits and is classified");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockMatrix_S4_loanRepaidAfterThirtyDays() public {
        _assertEveryCellRan(_runMatrix(4));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockMatrix_S5_writeOff() public {
        Row memory t = _runMatrix(5);
        assertEq(t.runs + t.outOfRatio + t.refused, 10 * DISTINCT_CELLS, "every write-off row is classified");
    }

    function test_lockMatrix_S6_lentOrdersResting() public {
        Row memory t = _runMatrix(6);
        assertGt(t.runs, 0, "lent orders rest on some cells");
    }

    function test_lockMatrix_S7_wallsHarvestedAfterExit() public {
        Row memory t = _runMatrix(7);
        assertGt(t.runs, 0, "walls rest on some cells");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockMatrix_S8_singleAssetLenders() public {
        _assertEveryCellRan(_runMatrix(8));
    }

    function test_lockMatrix_S9_dustHolders() public {
        Row memory t = _runMatrix(9);
        assertEq(t.runs, 3 * DISTINCT_CELLS, "every dust sink re-enters");
    }

    function test_lockMatrix_S9_dustHeldAtMultiplesOfTheLock_capturesThatShareOfTheLastExitFee() public {
        vm.pauseGasMetering();
        CaptureRow[4] memory rows;
        for (uint256 i; i < CELLS; ++i) {
            if (_cell(i).duplicate) continue;
            uint256 snapshot = vm.snapshotState();
            this.openCell(0, i);
            Capture[4] memory captures = this.dustCaptures();
            vm.revertToStateAndDelete(snapshot);
            for (uint256 j; j < 4; ++j) {
                _foldCapture(rows[j], captures[j]);
            }
        }
        _logCaptures(rows);
        for (uint256 j; j < 4; ++j) {
            assertEq(rows[j].runs, DISTINCT_CELLS, "every cell runs every dust size");
        }
        for (uint256 j = 1; j < 4; ++j) {
            assertEq(rows[j].stuck, 0, "a holding of whole locks always exits");
            assertGt(rows[j].measured, 0, "some fees are large enough to read the share to the ppm");
        }
        assertGe(rows[1].minSharePpm, 500_000 - 100, "one lock takes half the fee, to rounding");
        assertGe(rows[2].minSharePpm, 909_090 - 100, "ten locks take 10/11 of the fee, to rounding");
        assertGe(rows[3].minSharePpm, 990_099 - 100, "a hundred locks take 100/101 of the fee, to rounding");
    }

    function test_lockMatrix_S9_dustHeldAtMultiplesOfTheLock_onTheTwoMillionByOneMillionPool() public {
        _deployPair(18, 18, 2_000_000e18, 1_000_000e18);
        Capture[4] memory captures = this.dustCaptures();
        uint256[4] memory locks = [uint256(0), 1, 10, 100];
        for (uint256 j; j < 4; ++j) {
            Capture memory c = captures[j];
            string memory tag = string.concat("dust of ", vm.toString(locks[j]), " locks (0 = 1 wei)");
            emit log_named_uint(string.concat(tag, ": the lock (LP wei)"), c.lock);
            emit log_named_uint(string.concat(tag, ": LP held"), c.held);
            emit log_named_uint(string.concat(tag, ": token0 deposited (wei)"), c.deposit0);
            emit log_named_uint(string.concat(tag, ": token1 deposited (wei)"), c.deposit1);
            emit log_named_decimal_uint(string.concat(tag, ": token0 fee the last LP paid"), c.fee0, 18);
            emit log_named_decimal_uint(string.concat(tag, ": token1 fee the last LP paid"), c.fee1, 18);
            emit log_named_decimal_uint(string.concat(tag, ": token0 the dust took of it"), c.gain0, 18);
            emit log_named_decimal_uint(string.concat(tag, ": token1 the dust took of it"), c.gain1, 18);
        }
        assertLe(captures[0].gain0, captures[0].fee0 / captures[0].lock, "one wei takes about 1 / (lock + 1)");
        assertGe(
            captures[3].gain0 * 101, captures[3].fee0 * 100 - captures[3].fee0 / 1e6, "a hundred locks take 100/101"
        );
        assertLe(captures[3].deposit0, 1e7, "for a deposit of a few million wei");
    }

    function test_lockMatrix_S10_burnFees() public {
        Row memory t = _runMatrix(10);
        assertEq(t.runs, 3 * DISTINCT_CELLS, "every burn fee re-enters");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockMatrix_S11_loansOpenAtExit() public {
        Row memory t = _runMatrix(11);
        assertGt(t.runs, 0, "loans price on some cells");
    }

    function test_lockMatrix_S12_rampInProgress() public {
        _assertEveryCellRan(_runMatrix(12));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lockMatrix_S13_highAccrual() public {
        Row memory t = _runMatrix(13);
        _assertEveryCellRan(t);
        assertGt(t.flagged, 0, "the interest index doubles on both sides of some cells");
    }

    function test_lockMatrix_S14_twoCycles() public {
        _assertEveryCellRan(_runMatrix(14));
    }

    function test_lockMatrix_S15_stalePrice() public {
        _assertEveryCellRan(_runMatrix(15));
    }

    function test_lockMatrix_S16_routerReentry() public {
        _deployRouter();
        _assertEveryCellRan(_runMatrix(16));
    }

    function test_lockMatrix_S17_nearEmptyOps() public {
        _assertEveryCellRan(_runMatrix(17));
    }

    function test_lockMatrix_S18_roundTripsFasterThanTheBandDecays_guardRefusesABuyOnTheWalkedPriceSell() public {
        Row memory t = _runMatrix(18);
        _assertEveryCellRan(t);
        assertEq(t.flagged, DISTINCT_CELLS, "on every cell the walked priceSell refuses a buy within 50 round trips");
    }

    function test_genesisLock_storedEqualsDeadBalanceAndEvent() public {
        _newTokens(18, 6);
        vm.recordLogs();
        (bool ok,, uint256 lpMinted) = _tryCreate(1000e18 + 7, 2_400_000e6 + 3);
        assertTrue(ok, "genesis");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 locked;
        uint256 events;
        uint256 mintedInEvent;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.LiquidityLocked.selector) {
                locked = abi.decode(logs[i].data, (uint256));
                ++events;
            } else if (logs[i].topics[0] == IUniPoolPairCore.Mint.selector) {
                (,, mintedInEvent,) = abi.decode(logs[i].data, (uint128, uint128, uint256, bool));
            }
        }
        assertEq(events, 1, "the lock is announced exactly once");
        assertEq(locked, _lock(), "the event carries the stored lock");
        assertEq(_lpBalance(address(0xdead)), locked, "and the dead address holds it");
        assertEq(mintedInEvent, lpMinted, "Mint's lpMinted excludes the lock");
        assertEq(_lpBalance(lp), lpMinted, "the depositor holds lpMinted");
        _assertGenesisLock(1000e18 + 7, 2_400_000e6 + 3, lpMinted);

        vm.recordLogs();
        _mintAs(newcomer, 1e18, 2400e6);
        logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IUniPoolPairCore.LiquidityLocked.selector, "no lock after genesis");
        }
        assertEq(_lpBalance(address(0xdead)), locked, "a later mint locks nothing");
    }

    function test_genesisLock_isImmutableAfterGenesis() public {
        _newTokens(8, 6);
        (bool ok,, uint256 lpMinted) = _tryCreate(50e8 + 11, 5_000_000e6 + 13);
        assertTrue(ok, "genesis");
        uint256 lock = _lock();
        _assertGenesisLock(50e8 + 11, 5_000_000e6 + 13, lpMinted);
        _mintAs(newcomer, 1e8, 100_000e6);
        _swap(true, 1e7);
        _swap(false, 1_000_000e6);
        vm.prank(lp);
        pair.burn(lpMinted / 3, lp);
        assertEq(_lock(), lock, "the stored lock never moves");
        assertEq(_lpBalance(address(0xdead)), lock, "nor does the dead balance");
    }

    function test_burn_exemptionFollowsTheStoredLock() public {
        _newTokens(18, 6);
        (bool ok,, uint256 lpMinted) = _tryCreate(1000e18 + 7, 2_400_000e6 + 3);
        assertTrue(ok, "genesis");
        assertGt(_lock(), 1000, "the stored lock differs from the former constant");

        uint256 snapshot = vm.snapshotState();
        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.transfer(newcomer, 1);
        (,, bool feeExempt) = _burnAll(lp);
        assertFalse(feeExempt, "one wei held elsewhere keeps the fee");
        vm.revertToStateAndDelete(snapshot);

        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 supply = _supply();
        (uint256 paid0, uint256 paid1, bool exempt) = _burnAll(lp);
        assertTrue(exempt, "the holder of everything but the stored lock exits fee-free");
        assertEq(paid0, r0 * lpMinted / supply, "token0 paid at the exact fee-free share");
        assertEq(paid1, r1 * lpMinted / supply, "token1 paid at the exact fee-free share");
        assertEq(_supply(), _lock(), "only the lock remains");
    }

    function test_genesisLock_dominatesTheOldFloor() public {
        _newTokens(18, 18);
        (bool ok,, uint256 lpMinted) = _tryCreate(1_000_000e18 + 1, 1_000_000e18 + 3);
        assertTrue(ok, "genesis");
        _assertGenesisLock(1_000_000e18 + 1, 1_000_000e18 + 3, lpMinted);
        assertGe(_lock(), K, "an 18/18 pair at peg 1 locks at least K LP");
        assertGt(_lock(), 1000, "above the former fixed 1000-wei lock");
    }

    function test_genesisLock_nonDivisibleFixture() public {
        uint256 raw0 = 2_000_000e6 + 1;
        uint256 raw1 = 1000e18 + 17;
        _newTokens(6, 18);
        (bool ok,, uint256 lpMinted) = _tryCreate(raw0, raw1);
        assertTrue(ok, "genesis");
        uint256 lpTotal = lpMinted + _lock();
        assertTrue((K * lpTotal) % raw0 != 0, "the binding amount does not divide K x lpTotal: the ceil is visible");
        _assertGenesisLock(raw0, raw1, lpMinted);
        assertEq(_lock(), (K * lpTotal) / raw0 + 1, "the binding side rounds up by exactly one");
    }

    function test_genesisLock_bindsOnTheSideWithTheFewestRawUnits() public {
        _newTokens(18, 8);
        (bool ok,, uint256 lpMinted) = _tryCreate(1000e18 + 3, 24e8 + 7);
        assertTrue(ok, "genesis");
        uint256 lpTotal = lpMinted + _lock();
        _assertGenesisLock(1000e18 + 3, 24e8 + 7, lpMinted);
        assertGe(_lock() * (24e8 + 7), K * lpTotal, "the 8-decimals side keeps K raw units");
        assertGt(_lock() * (1000e18 + 3), 1e9 * K * lpTotal, "the 18-decimals side keeps far more");
    }

    function test_genesisLock_admitsALockAboveOnePercent() public {
        _newTokens(6, 18);
        (bool ok,, uint256 lpMinted) = _tryCreate(999_999, 1e30);
        assertTrue(ok, "a scarce side of 999,999 raw units locks more than 1 % and is admitted");
        _assertGenesisLock(999_999, 1e30, lpMinted);
        assertGt(_lock() * 100, lpMinted + _lock(), "the lock is above 1 % of the genesis");
    }

    function test_genesisLock_refusesALockOfTheWholeGenesis() public {
        _newTokens(18, 6);
        (bool ok, bytes4 selector,) = _tryCreate(1e24, K);
        assertFalse(ok, "a scarce side of K raw units would lock the whole genesis");
        assertEq(selector, IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector, "the gate's refusal");

        _newTokens(18, 6);
        uint256 lpMinted;
        (ok, selector, lpMinted) = _tryCreate(1e24, K + 1);
        assertTrue(ok, "a scarce side of K + 1 raw units leaves the depositor some LP");
        _assertGenesisLock(1e24, K + 1, lpMinted);
    }

    function test_genesisLock_refusalsStayTyped() public {
        _newTokens(18, 18);
        (bool ok, bytes4 selector,) = _tryCreate(1e16, 1e16);
        assertFalse(ok, "below the curve's scale floor");
        assertEq(selector, CryptoSwapMath.CryptoSwapInvalidInput.selector, "the curve refuses first");

        _newTokens(18, 18);
        (ok, selector,) = _tryCreate(1e18, 1e18 * WAD / PairConstants.MIN_PRICE_SCALE + 1e18);
        assertFalse(ok, "below the price-scale floor");
        assertEq(selector, IUniPoolPairCore.UniPoolPairPriceTooSmall.selector, "the peg floor refuses");

        _newTokens(18, 5);
        (ok, selector,) = _tryCreate(1e18, 1e18);
        assertFalse(ok, "a 5-decimals token");
        assertEq(selector, IUniPoolPairCore.UniPoolPairTokenDecimalsOutOfBand.selector, "the decimals band refuses");
    }

    function testFuzz_genesisLock_leavesAtLeastKRawPerSide(
        uint8 dSel0,
        uint8 dSel1,
        uint256 priceSeed,
        uint256 sizeSeed,
        uint256 jitter
    ) public {
        (uint8 d0, uint8 d1) = (uint8(bound(dSel0, 6, 18)), uint8(bound(dSel1, 6, 18)));
        (uint256 raw0, uint256 raw1) = _feasibleGenesis(d0, d1, priceSeed, sizeSeed, jitter);
        _newTokens(d0, d1);
        (bool ok, bytes4 selector, uint256 lpMinted) = _tryCreate(raw0, raw1);
        assertTrue(ok, string.concat("a feasible genesis is admitted: ", vm.toString(selector)));
        _assertGenesisLock(raw0, raw1, lpMinted);
    }

    function testFuzz_genesisLock_refusesAScarceSideOfAtMostKRaw(uint8 dSel0, uint8 dSel1, uint256 scarceSeed) public {
        (uint8 d0, uint8 d1) = (uint8(bound(dSel0, 6, 18)), uint8(bound(dSel1, 6, 18)));
        uint256 raw0 = (MIN_VALUE0 / 10 ** (18 - d0) + 1) * 1000;
        uint256 raw1 = bound(scarceSeed, 1, K);
        _newTokens(d0, d1);
        (bool ok, bytes4 selector,) = _tryCreate(raw0, raw1);
        assertFalse(ok, "a lock of the whole genesis is refused");
        assertEq(selector, IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector, "by the typed gate");
    }

    function testFuzz_genesisLock_fitsUint96AtDomainCorners(uint8 dSel0, uint8 dSel1, uint8 corner, uint256 jitter)
        public
    {
        (uint8 d0, uint8 d1) = (uint8(bound(dSel0, 6, 18)), uint8(bound(dSel1, 6, 18)));
        uint256 c = corner % 4;
        uint256 priceSeed = c < 2 ? 0 : type(uint256).max;
        uint256 sizeSeed = c % 2 == 0 ? 0 : type(uint256).max;
        (uint256 raw0, uint256 raw1) = _feasibleGenesis(d0, d1, priceSeed, sizeSeed, jitter);
        _newTokens(d0, d1);
        (bool ok, bytes4 selector, uint256 lpMinted) = _tryCreate(raw0, raw1);
        assertTrue(ok, string.concat("a domain corner is admitted: ", vm.toString(selector)));
        _assertGenesisLock(raw0, raw1, lpMinted);
        assertLe(_lock(), type(uint96).max / 1e5, "the lock keeps five orders of magnitude under uint96");
    }
}
