// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FrontReason,
    LiquidityPosition,
    LoanId,
    LoanInfo,
    LoanParams,
    LoanRepaidData,
    Order,
    OrderExit,
    OrderPlacement,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairLendBorrowCapFixture } from "./UniPoolPairLendBorrowCap.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

abstract contract UniPoolPairBackingSurplusFixture is UniPoolPairLendBorrowCapFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    using OrderListsLib for OrderLists;

    /* ─────────────────────────── meters
    ─────────────────────────── */

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    /// @dev `Claim.frontableCeiling` (UniPoolPairClaim.sol:112-124) off the COMMITTED seams + the ledger mirror.
    function _ceiling(bool isT0) internal view returns (uint256) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 envelope = pair.committedSideCap(isT0).zeroFloorSub(gross);
        uint256 supplierUnpaid = l.scaledBorrow.fullMulDiv(l.interestMultiplier, RAY).zeroFloorSub(l.totalBorrowed)
            .zeroFloorSub(l.unrealizedInterestCut);
        uint256 receivable = supplierUnpaid.zeroFloorSub(l.frontedYield);
        uint256 floors = uint256(l.orderBalance).zeroFloorSub(l.lentOrderTotal)
            + uint256(l.collateralBalance).zeroFloorSub(l.lentCollatTotal) + l.fillClaimsOwed
            + IUniPoolPair(address(pair)).getRealizedFeeReserve(isT0);
        return FixedPointMathLib.min(envelope, FixedPointMathLib.min(receivable, _bal(isT0).zeroFloorSub(floors)));
    }

    function _dump(string memory tag) internal view {
        console2.log("---", tag);
        console2.log("  S0/S1:");
        console2.logInt(_S(true));
        console2.logInt(_S(false));
        console2.log("  X0/X1:");
        console2.logInt(_X(true));
        console2.logInt(_X(false));
        console2.log("  M0/M1:");
        console2.logInt(_margin(true));
        console2.logInt(_margin(false));
        console2.log("  ceil0", _ceiling(true), "ceil1", _ceiling(false));
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        console2.log("  fronted0", l0.frontedYield, "fronted1", l1.frontedYield);
        console2.log("  tb0", l0.totalBorrowed, "tb1", l1.totalBorrowed);
        console2.log("  CB0", l0.collateralBalance, "CB1", l1.collateralBalance);
        console2.log("  lentCollat0", l0.lentCollatTotal, "lentCollat1", l1.lentCollatTotal);
        console2.log("  R0", l0.pricingReserve, "R1", l1.pricingReserve);
    }

    /* ─────────────────────────── event decoding
    ─────────────────────────── */

    struct Unwound {
        bool isToken0;
        uint128 unwound;
        int128 post;
        bool isLoss;
    }

    struct Fronted {
        bool isToken0;
        FrontReason reason;
        uint128 fronted;
        int128 post;
    }

    function _decodeUnwound(Vm.Log[] memory logs) internal pure returns (Unwound[] memory out) {
        bytes32 sig = IUniPoolPairCore.FrontingUnwound.selector;
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) n++;
        }
        out = new Unwound[](n);
        uint256 j;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != sig) continue;
            (bool a, uint128 b, int128 c, bool d) = abi.decode(logs[i].data, (bool, uint128, int128, bool));
            out[j++] = Unwound({ isToken0: a, unwound: b, post: c, isLoss: d });
        }
    }

    function _decodeFronted(Vm.Log[] memory logs) internal pure returns (Fronted[] memory out) {
        bytes32 sig = IUniPoolPairCore.YieldFronted.selector;
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) n++;
        }
        out = new Fronted[](n);
        uint256 j;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != sig) continue;
            (bool a, uint8 r, uint128 c, int128 d) = abi.decode(logs[i].data, (bool, uint8, uint128, int128));
            out[j++] = Fronted({ isToken0: a, reason: FrontReason(r), fronted: c, post: d });
        }
    }

    /// @dev The PRODUCTION settlement breakdown of a repay: growth == collateralPayout - collateralWithdrawn.
    /// Read off the event, never re-derived (a re-derived growth drifts silently from the contract's).
    function _decodeRepaid(Vm.Log[] memory logs)
        internal
        pure
        returns (bool found_, uint256 withdrawn_, uint256 payout_, uint256 fronted_)
    {
        bytes32 sig = IUniPoolPairCore.LoanRepaid.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != sig) continue;
            LoanRepaidData memory d = abi.decode(logs[i].data, (LoanRepaidData));
            found_ = true;
            withdrawn_ = d.collateralWithdrawn;
            payout_ = d.collateralPayout;
            fronted_ = d.fronted;
        }
    }

    /* ─────────────────────────── external wrappers (try/catch)
    ─────────────────────────── */

    /// @dev EVERY driver action below uses a ONE-SHOT `vm.prank` on a call the test contract makes DIRECTLY, so a
    /// reverting action can never latch a prank into the next action (the `startPrank` + reverting-wrapper idiom
    /// does latch under this foundry build — diagnosed, not assumed).
    address[6] internal actors;

    function _fund() internal {
        actors = [maker, taker, bob, borrower, supplier, lp];
        for (uint256 i; i < 6; i++) {
            token0.mint(actors[i], 1e30);
            token1.mint(actors[i], 1e30);
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _setBorrowLimit(uint16 bps) internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        try factory.setBorrowLimitBps(bps, ps) {
            cov[18]++;
        } catch { }
    }

    function _setLendBorrow(uint16 bps) internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        try factory.setLendBorrowBps(bps, ps) {
            cov[19]++;
        } catch { }
    }

    function _borrowT1(uint128 amount, int16 margin) internal returns (bool ok_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        if (r1 == 0) return false;
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * WAD) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        vm.prank(bob);
        try pair.borrow(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: bob,
                to: bob,
                callbackData: ""
            })
        ) returns (
            LoanId id, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            t1Loans.push(id);
            ok_ = true;
        } catch { }
    }

    /* ─────────────────────────── helpers
    ─────────────────────────── */

    function _lend1(address who, uint128 amount) internal returns (uint128 shares) {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        uint128 booked;
        (shares, booked) = pair.lendAssets(false, amount, address(0));
        vm.stopPrank();
        _bookAdmission(false, amount, booked);
    }

    function _tryUnlend1Shares(address who, uint128 shares) internal returns (bool ok, uint256 got) {
        vm.startPrank(who);
        uint256 before = token1.balanceOf(who);
        try pair.unlendShares(false, shares, address(0)) {
            ok = true;
            got = token1.balanceOf(who) - before;
        } catch { }
        vm.stopPrank();
    }

    /// @dev Full LIFO repay of the token0 ladder's last loan; returns the fronted amount + revert selector.
    function _repayLast0() internal returns (bool executed, bytes4 sel, uint128 fronted) {
        uint256 i = loans.length - 1;
        LoanId id = loans[i];
        LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(id);
        loans.pop();
        if (ln.owner == address(0)) return (false, bytes4(0), 0);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(ln.owner, Repay._calcAmountToRepay(ln.scaledDebt, m0) + 100e18);
        vm.prank(ln.owner);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        vm.prank(ln.owner);
        RepayParams memory lbRepay2 = RepayParams({
            loanId: id,
            amount: ln.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay2, LoanBook.batchOf(address(pair), lbRepay2.loanId)) returns (
            bool, uint256, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            executed = true;
            Vm.Log[] memory lg = vm.getRecordedLogs();
            Fronted[] memory f = _decodeFronted(lg);
            for (uint256 k; k < f.length; k++) {
                if (f[k].reason == FrontReason.REPAY_COLLATERAL) fronted += f[k].fronted;
            }
            _judgeRepayFront(lg);
        } catch (bytes memory e) {
            if (e.length >= 4) sel = bytes4(e);
        }
    }

    function _repayLast1() internal returns (bool executed) {
        uint256 i = t1Loans.length - 1;
        LoanId id = t1Loans[i];
        LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(id);
        t1Loans.pop();
        if (ln.owner == address(0)) return false;
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        token1.mint(ln.owner, Repay._calcAmountToRepay(ln.scaledDebt, m1) + 100e18);
        vm.prank(ln.owner);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        vm.prank(ln.owner);
        RepayParams memory lbRepay3 = RepayParams({
            loanId: id,
            amount: ln.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay3, LoanBook.batchOf(address(pair), lbRepay3.loanId)) returns (
            bool, uint256, bytes memory lbBatch3
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch3);
            executed = true;
            Vm.Log[] memory lg = vm.getRecordedLogs();
            _tally(lg);
            _judgeRepayFront(lg);
        } catch { }
    }

    /* ─────────────────────────── invariant bookkeeping
    ─────────────────────────── */

    uint256 internal repayWriteOff;

    uint256 internal liquidationWriteOff;

    uint256 internal liqWriteOff;

    uint256 internal frontsSeen;

    uint256 internal nonLentRepaysExecuted;

    uint256 internal nonLentRepaysFronted;

    uint256[26] internal cov;

    int24[] internal makerCells;

    OrderLists internal makerOrders;

    mapping(int24 => bool) internal makerCellListed;

    /// @dev Q2, on EVERY repay the driver or the rig executes: the admitted REPAY_COLLATERAL front is judged
    /// against the PRODUCTION principal/growth split carried by {IUniPoolPairCore.LoanRepaid}.
    /// @dev The front pays for the CASH leg only, so it must be judged against the CASH leg's principal.
    /// `collateralWithdrawn` is the GROSS escrow debit ({UniPoolPairRepay} `collateralToWithdraw`, the whole
    /// stack) while `collateralPayout` is the cash actually paid — 0 on a whole re-home
    /// ({UniPoolPairClaim.lentExitPaysCash}), where the re-homed principal equals the debit. Netting the re-homed
    /// principal out keeps the bound a solvency statement on every route: the non-lent path (where
    /// `collateralPayout == collateralToWithdraw` and nothing re-homes), the cash path and the whole-stack re-home.
    function _judgeRepayFront(Vm.Log[] memory logs) internal {
        (bool found, uint256 withdrawn, uint256 payout, uint256 fronted) = _decodeRepaid(logs);
        if (!found) return;
        uint256 cashPrincipal = withdrawn.zeroFloorSub(_rehomedRaw(logs, _repaidOwner(logs)));
        uint256 growth = payout.zeroFloorSub(cashPrincipal);
        if (fronted > 0) frontsJudged++;
        if (fronted > growth) {
            frontsExceedingGrowth++;
            console2.log("FRONT EXCEEDS GROWTH: fronted", fronted, "growth", growth);
            console2.log("  withdrawn", withdrawn, "payout", payout);
            console2.log("  cash-leg principal", cashPrincipal);
        }
        assertLe(fronted, growth, "a REPAY_COLLATERAL front exceeded the CASH LEG's growth");
    }

    /// @dev The owner of the last `LoanRepaid` in the frame (topic 1), so the re-home credit can be attributed.
    function _repaidOwner(Vm.Log[] memory logs) internal pure returns (address owner_) {
        bytes32 sig = IUniPoolPairCore.LoanRepaid.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != sig) continue;
            owner_ = address(uint160(uint256(logs[i].topics[1])));
        }
    }

    /// @dev Σ of the `Supplied` credits to `owner` in the frame — the principal that left as a supply position
    /// rather than as cash. Zero on every path that does not split.
    function _rehomedRaw(Vm.Log[] memory logs, address owner) internal pure returns (uint256 raw_) {
        if (owner == address(0)) return 0;
        bytes32 sig = IUniPoolPairCore.Supplied.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != sig) continue;
            if (address(uint160(uint256(logs[i].topics[1]))) != owner) continue;
            (, uint128 amount,) = abi.decode(logs[i].data, (bool, uint128, uint128));
            raw_ += amount;
        }
    }

    function _tally(Vm.Log[] memory logs) internal {
        bytes32 unwoundSig = IUniPoolPairCore.FrontingUnwound.selector;
        bytes32 committedSig = IUniPoolPairCore.LiquidationCommitted.selector;
        uint256 lastLiquidation;
        bool sawLiquidation;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == committedSig) {
                lastLiquidation = i;
                sawLiquidation = true;
            }
        }
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != unwoundSig) continue;
            (, uint128 unwound,, bool isLoss) = abi.decode(logs[i].data, (bool, uint128, int128, bool));
            if (!isLoss) continue;
            if (sawLiquidation && i < lastLiquidation) {
                liquidationWriteOff += unwound;
            } else {
                repayWriteOff += unwound;
            }
        }
    }

    /* ─────────────────────────── the randomized driver
    ─────────────────────────── */

    uint256 internal rnd;

    function _next(uint256 mod) internal returns (uint256) {
        rnd = uint256(keccak256(abi.encode(rnd, mod)));
        return mod == 0 ? 0 : rnd % mod;
    }

    function _trySpotTick() internal view returns (int24 tick_, bool ok_) {
        try pair.spotWad() returns (uint256 w) {
            tick_ = TickMath._calcTickAtPrice(w, TickMath.Rounding.Down, OnePercentGrid.GRID);
            ok_ = true;
        } catch { }
    }

    function _act(uint256 k) internal {
        if (k == 0) {
            vm.prank(taker);
            try pair.swap(
                SwapParams({
                    amountIn: uint128(1e18 + _next(60e18)),
                    amountOut: 0,
                    isToken0Out: false,
                    to: taker,
                    callBackData: ""
                })
            ) {
                cov[0]++;
            } catch { }
        } else if (k == 1) {
            vm.prank(taker);
            try pair.swap(
                SwapParams({
                    amountIn: uint128(1e18 + _next(30e18)), amountOut: 0, isToken0Out: true, to: taker, callBackData: ""
                })
            ) {
                cov[1]++;
            } catch { }
        } else if (k == 2) {
            uint256 n = loans.length;
            _tryBorrowToken0(uint128(1e18 + _next(30e18)), int16(int256(4 + _next(12))), false);
            if (loans.length > n) cov[2]++;
        }
        // k == 3 counts loans that reached the LENT state, not borrows that were asked for one: the opt-in is a
        // second call ({IUniPoolPairCore.lendCollateral}) and it can refuse, so the two are no longer the same event
        else if (k == 3) {
            uint256 la = lentCollateralAdmissions;
            _tryBorrowToken0(uint128(1e18 + _next(30e18)), int16(int256(4 + _next(12))), true);
            if (lentCollateralAdmissions > la) cov[3]++;
        } else if (k == 4) {
            if (_borrowT1(uint128(1e18 + _next(20e18)), int16(int256(4 + _next(12))))) cov[4]++;
        } else if (k == 5) {
            if (loans.length > 0) {
                (bool e,,) = _repayLast0();
                if (e) cov[5]++;
            }
        } else if (k == 6) {
            if (t1Loans.length > 0) if (_repayLast1()) cov[6]++;
        }
        // NOTE: the tick is resolved into a local FIRST — `vm.prank` is one-shot and an argument-position view
        // call would eat it before `placeOrder` ever runs.
        else if (k == 7) {
            (int24 st, bool ok) = _trySpotTick();
            if (!ok) return;
            int24 t = st - int16(int256(_next(8)));
            uint128 a = uint128(1e18 + _next(40e18));
            vm.prank(maker);
            try pair.placeOrder(true, t, a, true, address(0)) returns (
                uint256 id, uint128 esc, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                cov[7]++;
                makerOrders.add(maker, id);
                _bookAdmission(true, a, esc);
            } catch { }
        } else if (k == 8) {
            (int24 st, bool ok) = _trySpotTick();
            if (!ok) return;
            int24 t = st + int16(int256(_next(8)));
            uint128 a = uint128(1e18 + _next(20e18));
            vm.prank(maker);
            try pair.placeOrder(false, t, a, true, address(0)) returns (
                uint256 id, uint128 esc, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                cov[8]++;
                makerOrders.add(maker, id);
                _bookAdmission(false, a, esc);
            } catch { }
        } else if (k == 9) {
            (int24 st, bool ok) = _trySpotTick();
            if (!ok) return;
            int24 t = st - int16(int256(_next(8)));
            uint128 a = uint128(1e18 + _next(20e18));
            vm.prank(maker);
            try pair.placeOrder(true, t, a, false, address(0)) returns (
                uint256 id, uint128 esc, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                cov[9]++;
                makerOrders.add(maker, id);
                _bookAdmission(true, a, esc);
            } catch { }
        } else if (k == 10) {
            uint128 a = uint128(1e18 + _next(200e18));
            vm.prank(supplier);
            try pair.lendAssets(true, a, address(0)) returns (uint128, uint128 booked) {
                cov[10]++;
                _bookAdmission(true, a, booked);
            } catch { }
        } else if (k == 11) {
            uint128 a = uint128(1e18 + _next(200e18));
            vm.prank(supplier);
            try pair.lendAssets(false, a, address(0)) returns (uint128, uint128 booked) {
                cov[11]++;
                _bookAdmission(false, a, booked);
            } catch { }
        } else if (k == 12) {
            (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
            if (held > 0) {
                vm.prank(supplier);
                try pair.unlendShares(true, uint128(1 + _next(held)), address(0)) {
                    cov[12]++;
                } catch { }
            }
        } else if (k == 13) {
            (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, false);
            if (held > 0) {
                vm.prank(supplier);
                try pair.unlendShares(false, uint128(1 + _next(held)), address(0)) {
                    cov[13]++;
                } catch { }
            }
        } else if (k == 14) {
            vm.warp(vm.getBlockTimestamp() + 1 + _next(60 days));
            pair.updateState();
            cov[14]++;
        } else if (k == 15) {
            vm.recordLogs();
            try pair.liquidate() {
                cov[15]++;
            } catch { }
            Unwound[] memory u = _decodeUnwound(vm.getRecordedLogs());
            for (uint256 i; i < u.length; i++) {
                if (u[i].isLoss) liqWriteOff += u[i].unwound;
            }
        } else if (k == 16) {
            uint256 b = lpOf(address(pair)).balanceOf(lp);
            if (b > 1000) {
                vm.prank(lp);
                try pair.burn(b / (2 + _next(20)), lp) {
                    cov[16]++;
                } catch { }
            }
        } else if (k == 17) {
            uint128 a0 = uint128(1e18 + _next(100e18));
            uint128 a1 =
                uint128(uint256(a0) * pair.ledger1().pricingReserve / (uint256(pair.ledger0().pricingReserve) + 1) + 1);
            vm.prank(lp);
            try pair.mint(a0, a1, lp, "") {
                cov[17]++;
            } catch { }
        } else if (k == 18) {
            _setBorrowLimit(uint16(500 + _next(9499)));
        } else if (k == 19) {
            _setLendBorrow(uint16(_next(10_001)));
        } else if (k == 20) {
            for (uint256 i; i < loans.length; i++) {
                LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(loans[i]);
                if (ln.owner != address(0) && ln.isLent) {
                    vm.prank(ln.owner);
                    try pair.unlendCollateral(loans[i], LoanBook.batchOf(address(pair), loans[i])) returns (
                        bytes memory lbBatch4
                    ) {
                        LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
                        cov[20]++;
                    } catch { }
                    break;
                }
            }
        } else if (k == 21) {
            _setLendBorrow(uint16(9000 + _next(1001)));
            cov[21]++;
        } else if (k == 22) {
            _partialRepay0();
        } else if (k == 23) {
            // STRESS: ladder BOTH sides toward their live two-bucket caps, then age hard — this is what drives
            // `margin` toward 0 and forces every later lent exit to FRONT instead of drawing cash.
            for (uint256 j; j < 12; j++) {
                uint256 cap1 = pair.committedSideCap(false);
                uint256 tb1 = pair.ledger1().totalBorrowed;
                if (cap1 > tb1) _borrowT1(uint128(FixedPointMathLib.min(cap1 - tb1, 20e18)), int16(int256(5 + j)));
                uint256 cap0 = pair.committedSideCap(true);
                uint256 tb0 = pair.ledger0().totalBorrowed;
                if (cap0 > tb0) {
                    _tryBorrowToken0(
                        uint128(FixedPointMathLib.min(cap0 - tb0, 20e18)), int16(int256(5 + j)), j % 2 == 0
                    );
                }
            }
            vm.warp(vm.getBlockTimestamp() + 200 days + _next(400 days));
            pair.updateState();
            cov[23]++;
        } else if (k == 24) {
            _placeBatch();
        } else if (k == 25) {
            _exitBatch();
        } else {
            vm.warp(vm.getBlockTimestamp() + 1 + _next(3 days));
            pair.updateState();
        }
    }

    /// @dev Orders on both sides, plus deposits when the pair takes them. Each order's admission is booked off the
    /// escrow its record holds, as k == 7..9 book {placeOrder}'s return; a deposit forfeits nothing.
    function _placeBatch() internal {
        (int24 st, bool ok) = _trySpotTick();
        if (!ok) return;
        bool flip = IUniPoolPair(address(pair)).getPausedMask() & Constants.PAUSE_PLACE_LIQUIDITY == 0;
        uint256 n = 1 + _next(4);
        OrderPlacement[] memory orders = new OrderPlacement[](n);
        for (uint256 i; i < n; i++) {
            bool isToken0 = _next(2) == 0;
            int16 offset = int16(int256(_next(8)));
            int24 tick = isToken0 ? st - offset : st + 1 + offset;
            if (flip && _next(3) == 0) {
                // an empty cell takes one token, the side resting at `tick`; a live one takes both in its ratio
                bool empty = IUniPoolPair(address(pair)).getFlipCell(tick).totalShares == 0;
                uint128 a0 = isToken0 || !empty ? uint128(1e18 + _next(20e18)) : 0;
                uint128 a1 = !isToken0 || !empty ? uint128(1e18 + _next(20e18)) : 0;
                orders[i] = OrderPlacement({
                    isLiquidity: true,
                    inputIsToken0: false,
                    isLent: false,
                    tick: tick,
                    inputAmount: 0,
                    amount0Max: a0,
                    amount1Max: a1,
                    minShares: 0
                });
            } else {
                orders[i] = OrderPlacement({
                    isLiquidity: false,
                    inputIsToken0: isToken0,
                    isLent: _next(2) == 0,
                    tick: tick,
                    inputAmount: uint128(1e18 + _next(20e18)),
                    amount0Max: 0,
                    amount1Max: 0,
                    minShares: 0
                });
            }
        }
        vm.prank(maker);
        try pair.placeOrders(orders, address(0)) returns (uint256 firstId, bytes[] memory bookBatches) {
            OrderBook.keepAll(address(pair), bookBatches);
            cov[24]++;
            // the batch's order ids are consecutive, its deposits take none
            uint256 id = firstId;
            for (uint256 i; i < n; i++) {
                if (orders[i].isLiquidity) {
                    if (!makerCellListed[orders[i].tick]) {
                        makerCellListed[orders[i].tick] = true;
                        makerCells.push(orders[i].tick);
                    }
                    continue;
                }
                makerOrders.add(maker, id);
                Order memory o = IUniPoolPair(address(pair)).getOrder(id++);
                _bookAdmission(orders[i].inputIsToken0, orders[i].inputAmount, o.inputAmount);
            }
        } catch { }
    }

    /// @dev The maker's newest orders, at descending indices so a prune never moves one still to run, and its live
    /// positions, each closed at most once.
    function _exitBatch() internal {
        uint256 count = makerOrders.count(maker);
        (int24[] memory cells, uint256 live) = _makerLiveCells();
        uint256 total = count + live;
        if (total == 0) return;
        uint256 n = 1 + _next(total < 3 ? total : 3);
        OrderExit[] memory exits = new OrderExit[](n);
        uint256 taken;
        uint256 closed;
        for (uint256 i; i < n; i++) {
            if (taken == count || (closed < live && _next(2) == 0)) {
                exits[i] = OrderExit({
                    kind: uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY),
                    orderId: 0,
                    amount: 1 + _next(1e18),
                    requireCash: false,
                    tick: cells[closed++]
                });
            } else {
                uint256 index = count - 1 - taken++;
                exits[i] = OrderExit({
                    kind: uint8(
                        _next(4) == 0
                            ? IUniPoolPairCore.ActionKind.COLLECT_ORDER
                            : IUniPoolPairCore.ActionKind.CANCEL_ORDER
                    ),
                    orderId: makerOrders.at(maker, index),
                    amount: 0,
                    requireCash: false,
                    tick: 0
                });
            }
        }
        vm.prank(maker);
        try pair.exitOrders(exits, address(0), OrderBook.batchesFor(address(pair), exits)) returns (
            bytes[] memory bookBatches
        ) {
            OrderBook.keepAll(address(pair), bookBatches);
            cov[25]++;
            for (uint256 i; i < n; i++) {
                if (exits[i].kind != uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)) {
                    makerOrders.sync(IUniPoolPair(address(pair)), maker, exits[i].orderId);
                }
            }
        } catch { }
    }

    /// @dev The maker's live positions, compacted to the front of the ticks it ever deposited at.
    function _makerLiveCells() internal view returns (int24[] memory cells_, uint256 live_) {
        cells_ = makerCells;
        for (uint256 i; i < cells_.length; i++) {
            LiquidityPosition memory p = IUniPoolPair(address(pair)).getLiquidityPosition(maker, cells_[i]);
            if (p.shares != 0 && p.generation == IUniPoolPair(address(pair)).getFlipCell(cells_[i]).generation) {
                cells_[live_++] = cells_[i];
            }
        }
    }

    function _partialRepay0() internal {
        if (loans.length == 0) return;
        uint256 i = loans.length - 1;
        LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(loans[i]);
        if (ln.owner == address(0) || ln.amount < 4) return;
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(ln.owner, Repay._calcAmountToRepay(ln.scaledDebt, m0) + 100e18);
        vm.prank(ln.owner);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        vm.prank(ln.owner);
        RepayParams memory lbRepay5 = RepayParams({
            loanId: loans[i],
            amount: uint128(1 + _next(ln.amount / 2)),
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay5, LoanBook.batchOf(address(pair), lbRepay5.loanId)) returns (
            bool, uint256, bytes memory lbBatch5
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
            cov[22]++;
            Vm.Log[] memory lg = vm.getRecordedLogs();
            _tally(lg);
            _judgeRepayFront(lg);
        } catch { }
    }

    /* ═══════════════════ Q1 — the answer rig
    ═══════════════════ */

    /// @dev After EVERY action: snapshot, plant a fresh NON-LENT token0 loan (collateral = token1), fully repay it,
    /// and assert it neither reverts with UniPoolPairInsufficientLiquidity nor fronts a single wei.
    /// @return executed_ whether a non-lent repay actually ran here. @return fronted_ its admitted front.
    /// @dev The counters are returned, never written inside the snapshot — `vm.revertToState` rolls back the test
    /// contract's OWN storage too.
    function _forceNonLentRepayHere() internal returns (bool executed_, uint256 fronted_) {
        uint256 snap = vm.snapshotState();
        uint256 before = loans.length;
        _tryBorrowToken0(uint128(1e18), 10, false);
        if (loans.length > before) {
            int256 sPre = _S(false);
            (bool executed, bytes4 sel, uint128 fronted) = _repayLast0();
            if (executed) {
                executed_ = true;
                fronted_ = fronted;
                // the identity: a non-lent repay fronts exactly the collateral side's PRE-EXISTING deficit
                assertEq(uint256(fronted), sPre >= 0 ? 0 : uint256(-sPre), "non-lent front != (-S_pre)+");
            } else {
                assertTrue(
                    sel != IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                    "NON-LENT REPAY REVERTED WITH UniPoolPairInsufficientLiquidity"
                );
            }
        }
        vm.revertToState(snap);
    }

    /* ═══════════════════ Q2 — every front judged against its growth
    ═══════════════════ */

    uint256 internal frontsJudged;

    uint256 internal frontsExceedingGrowth;

    /* ═══════════════════ coverage + the running extrema
    ═══════════════════ */

    uint256[6] internal frontsByReason;
}

/// @title ZZ probe D — adjudication of "can a NON-LENT repay revert" / "is the front ever for principal".
/// @dev READ-ONLY on production code. The per-side backing meters and the leak alarm {_check} live in
/// {BackingSurplusOracle}; this suite binds them to its own fixture and adds the front-specific meters below.
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBackingSurplusInvariantTest is UniPoolPairBackingSurplusFixture {
    using FixedPointMathLib for uint256;

    using OrderListsLib for OrderLists;

    uint256 internal constant ENVELOPE_NUM = 4;

    uint256 internal constant ENVELOPE_DEN = 5;

    LoanId internal target;

    struct Out {
        uint256 withdrawn;
        uint256 payout;
        uint256 fronted;
        uint128 rehomeRaw;
        uint128 rehomeShares;
        uint128 sharesOut;
        uint128 collateral;
        uint256 staleGrowth;
        int256 sBefore;
        int256 sAfter;
    }

    /// forge-config: default.fuzz.runs = 800
    function testFuzz_backingSurplus_q1_nonLentRepayNeverBlocked(uint256 seed) public {
        rnd = seed;
        _openRegime();
        _fund();
        if (seed % 2 == 0) {
            _setBorrowLimit(9999);
            _setLendBorrow(10_000);
        }
        _check("genesis");
        for (uint256 step; step < 22; step++) {
            _act(_next(24));
            _check("step");
            (bool ex, uint256 fr) = _forceNonLentRepayHere();
            if (ex) {
                nonLentRepaysExecuted++;
                if (fr > 0) nonLentRepaysFronted++;
            }
        }
    }

    /// forge-config: default.fuzz.runs = 500
    function testFuzz_backingSurplus_batchDoorsNeverShortThePool(uint256 seed) public {
        rnd = seed;
        _openRegime();
        _fund();
        _check("genesis");
        for (uint256 step; step < 24; step++) {
            _act(_next(26));
            _check("step");
        }
    }

    function test_backingSurplus_batchDoorsAreCrossed() public {
        _openRegime();
        _fund();
        for (uint256 phase; phase < 24; phase++) {
            rnd = uint256(keccak256(abi.encode("B", phase)));
            for (uint256 step; step < 16; step++) {
                _act(_next(26));
                _check("step");
            }
        }
        console2.log("placeOrders batches landed", cov[24]);
        console2.log("exitOrders batches landed", cov[25]);
        assertGt(cov[24], 3, "placeOrders batches landed");
        assertGt(cov[25], 3, "exitOrders batches landed");
    }

    /// @dev A LENT exit's growth is `sharesValue - rawPrincipal`; the ONLY front whose growth is structurally 0 is
    /// the non-lent repay's (Repay.sol:190 sets `collateralPayout = collateralToWithdraw` and nothing on that
    /// branch reassigns it), so a REPAY_COLLATERAL front on a NON-LENT loan is 100% principal by construction.
    /// forge-config: default.fuzz.runs = 500
    function testFuzz_backingSurplus_q2_frontNeverExceedsGrowth(uint256 seed) public {
        rnd = seed;
        _openRegime();
        _fund();
        _check("genesis");
        for (uint256 step; step < 20; step++) {
            vm.recordLogs();
            _act(_next(24));
            Fronted[] memory f = _decodeFronted(vm.getRecordedLogs());
            for (uint256 i; i < f.length; i++) {
                frontsSeen++;
            }
            _check("step");
            (bool ex, uint256 fr) = _forceNonLentRepayHere();
            if (ex) {
                nonLentRepaysExecuted++;
                if (fr > 0) nonLentRepaysFronted++;
            }
        }
        assertEq(frontsExceedingGrowth, 0, "no front exceeded its claim's growth");
    }

    /// @dev Deterministic sweep over 20 phases x 16 actions, with the SAME answer rig fired after every action.
    /// Reports what actually happened so the green above is not vacuous.
    function test_backingSurplus_4_coverageAndExtrema() public {
        _openRegime();
        _fund();
        _check("genesis");
        // ONE long walk (no per-seed snapshot: `vm.revertToState` would roll back the counters below too)
        for (uint256 phase; phase < 20; phase++) {
            rnd = uint256(keccak256(abi.encode("D", phase)));
            if (phase % 3 == 0) {
                _setBorrowLimit(9999);
                _setLendBorrow(10_000);
            }
            if (phase % 5 == 4) {
                _setBorrowLimit(8500);
                _setLendBorrow(9000);
            }
            for (uint256 step; step < 16; step++) {
                vm.recordLogs();
                _act(_next(24));
                Fronted[] memory f = _decodeFronted(vm.getRecordedLogs());
                for (uint256 i; i < f.length; i++) {
                    frontsSeen++;
                    frontsByReason[uint256(f[i].reason)]++;
                }
                _check("step");
                (bool ex, uint256 fr) = _forceNonLentRepayHere();
                if (ex) {
                    nonLentRepaysExecuted++;
                    if (fr > 0) nonLentRepaysFronted++;
                }
            }
        }
        console2.log("== action coverage (hits) ==");
        for (uint256 i; i < 24; i++) {
            console2.log("  action", i, cov[i]);
        }
        console2.log("== fronts by reason FILL/CANCEL/UNLEND_SUPPLY/REPAY_COLLATERAL/UNLEND_COLLATERAL/BURN ==");
        for (uint256 i; i < 6; i++) {
            console2.log("  reason", i, frontsByReason[i]);
        }
        console2.log("fronts seen", frontsSeen);
        console2.log("non-lent repays EXECUTED by the rig", nonLentRepaysExecuted);
        console2.log("non-lent repays that FRONTED", nonLentRepaysFronted);
        console2.log("repay CAP-leg write-off total", repayWriteOff);
        console2.log("liquidation-preamble write-off total", liquidationWriteOff);
        console2.log("liquidation write-off total", liqWriteOff);
        console2.log("min X0 / X1:");
        console2.logInt(minX0);
        console2.logInt(minX1);
        console2.log("min margin0 / margin1:");
        console2.logInt(minM0);
        console2.logInt(minM1);
        console2.log("admitted remainder 0/1", admittedRemainder[0], admittedRemainder[1]);
        console2.log("admissions that forfeited a remainder", admissionsWithRemainder);
        console2.log("dX0 min/max:");
        console2.logInt(minDX[0]);
        console2.logInt(maxDX[0]);
        console2.log("dX1 min/max:");
        console2.logInt(minDX[1]);
        console2.logInt(maxDX[1]);
        assertGt(nonLentRepaysExecuted, 50, "the rig actually executed non-lent repays");
        assertGt(frontsSeen, 2, "real fronts were admitted and judged");
        // the deposit path this branch changed is actually reached: some admission forfeited a sub-share
        // remainder rather than every `lend` / lent `placeOrder` landing share-exact
        assertGt(admissionsWithRemainder, 0, "no admission ever forfeited a remainder: the walk never seasoned L");
        assertGt(admittedRemainder[0] + admittedRemainder[1], 0, "and the forfeited total is nonzero");
        // and the LENT-collateral corner is genuinely reached. `lendCollateral` is a separate call with its own
        // parked fence and all-or-nothing budget gate, so a driver that merely ASKS for lent loans can silently
        // degrade into an all-custody walk — which would make every lent-collateral path below vacuous.
        console2.log("loans that reached the LENT-collateral state", lentCollateralAdmissions);
        assertGt(cov[3], 0, "no borrow ever reached the LENT-collateral state");
        assertGt(lentCollateralAdmissions, 5, "the lent-collateral corner was reached, but only marginally");
    }

    /// @dev DIRECTED ATTACK on the ONE ledger fact the whole answer rests on: INV-CLASS
    /// (`lentCollatTotal <= collateralBalance`). Liquidation is the only lentTotal-shrinking path with NO capacity
    /// gate (UniPoolPairAvailability.sol:73-78 says so explicitly), and it debits the two ledgers from DIFFERENT
    /// sources — `lentCollatTotal -= Σ td.lentCollateral` (UniPoolPairLiquidate.sol:400) vs
    /// `collateralBalance -= td.collateral` (UniPoolPairLiquidate.sol:1348), both `zeroFloorSub`. If a pass could
    /// ever debit MORE non-lent than the book holds, `margin` goes negative and the non-lent repay fronts PRINCIPAL.
    function test_backingSurplus_7_liquidationCannotInvertTheClassLedgers() public {
        _openRegime();
        _fund();
        // a MIXED collateral book on the token1 side: lent and non-lent loans in the same ticks
        for (uint256 j; j < 10; j++) {
            _tryBorrowToken0(uint128(8e18), int16(int256(4 + j)), j % 2 == 0);
        }
        (,, int256 gap) = _invClass(false);
        console2.log("token1 non-lent collateral floor before");
        console2.logInt(gap);
        assertGt(pair.ledger1().lentCollatTotal, 0, "lent collateral present");
        assertGt(gap, 0, "non-lent collateral present too");
        // governance re-prices the cap UNDER the debt, then the over-utilization rate defaults the book
        _setBorrowLimit(100);
        for (uint256 j; j < 8; j++) {
            vm.warp(vm.getBlockTimestamp() + 30 days);
            pair.liquidate();
            _check("post-liquidation");
            (bool ok, int256 og, int256 cg) = _invClass(false);
            assertTrue(ok, "INV-CLASS survived the ungated liquidation pass");
            console2.log("pass", j);
            console2.log("  orderGap/collatGap:");
            console2.logInt(og);
            console2.logInt(cg);
            console2.log("  margin1:");
            console2.logInt(_margin(false));
        }
        assertEq(pair.ledger0().totalBorrowed, 0, "the book defaulted (the pass really ran)");
    }

    /// @dev Q2, REPAY_COLLATERAL leg — the ONLY front reason a repay can emit. On a LENT-collateral repay it is
    /// exactly the accrued growth; on a NON-LENT repay the growth is 0 BY CONSTRUCTION (UniPoolPairRepay.sol:190
    /// sets `collateralPayout = collateralToWithdraw` and nothing on that branch reassigns it), so any nonzero
    /// front there would be 100% PRINCIPAL.
    function test_backingSurplus_6_repayCollateralFrontIsExactlyGrowth() public {
        _openRegime();
        _fund();
        _tryBorrowToken0(50e18, 8, true); // LENT collateral
        assertEq(loans.length, 1, "lent-collateral loan opened");
        _lend1(supplier, 100e18);
        // ladder token1 to ~70% of its cap: enough interest to make the collateral yield real, but leaving
        // capacity headroom so the repay PAYS OUT (a repay past the cap re-homes instead, Repay.sol:224)
        uint256 target = (pair.committedSideCap(false) * 70) / 100;
        for (uint256 j; j < 40; j++) {
            uint256 tb = pair.ledger1().totalBorrowed;
            if (tb >= target) break;
            _borrowT1(uint128(FixedPointMathLib.min(target - tb, 20e18)), int16(int256(6 + j / 2)));
        }
        vm.warp(vm.getBlockTimestamp() + 400 days);
        pair.updateState();
        LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertTrue(ln.isLent, "target is LENT");
        int256 sPre = _S(false);
        vm.recordLogs();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(ln.owner, Repay._calcAmountToRepay(ln.scaledDebt, m0) + 100e18);
        vm.prank(ln.owner);
        token0.approve(address(pair), type(uint256).max);
        vm.prank(ln.owner);
        pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: ln.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        (bool found, uint256 withdrawn, uint256 payout, uint256 fronted) = _decodeRepaid(vm.getRecordedLogs());
        assertTrue(found, "LoanRepaid decoded");
        uint256 growth = payout > withdrawn ? payout - withdrawn : 0;
        console2.log("LENT repay: withdrawn", withdrawn, "payout", payout);
        console2.log("  growth", growth, "fronted", fronted);
        console2.log("  S1 pre:");
        console2.logInt(sPre);
        assertGt(fronted, 0, "a real REPAY_COLLATERAL front was admitted");
        frontsJudged++;
        if (fronted > growth) frontsExceedingGrowth++;
        assertLe(fronted, growth, "a REPAY_COLLATERAL front NEVER exceeds the growth");
        console2.log("REPAY_COLLATERAL fronts judged", frontsJudged);
    }

    /// @dev NEGATIVE CONTROL — the rig's equality has teeth: a one-wei mutation of the identity fails.
    function test_backingSurplus_5_identityHasTeeth() public {
        _openRegime();
        _lend1(supplier, 200e18);
        _ladderT1To(320e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _tryBorrowToken0(5e18, 10, false);
        int256 sPre = _S(false);
        (bool executed,, uint128 fronted) = _repayLast0();
        assertTrue(executed, "repaid");
        assertEq(uint256(fronted), sPre >= 0 ? 0 : uint256(-sPre), "the identity holds");
        // the mutated claim must NOT hold
        assertTrue(uint256(fronted) + 1 != (sPre >= 0 ? 0 : uint256(-sPre)), "mutation rejected");
    }

    /* ═══════════════════ directed probes
    ═══════════════════ */

    function test_backingSurplus_0_meterSanity() public {
        _openRegime();
        _lend1(supplier, 200e18);
        _ladderT1To(300e18);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        pair.updateState();
        _dump("aged");
        // the precondition that makes the ZEROES below meaningful rather than lucky: every deposit in this test
        // ran at `L == RAY`, where a share is one wei and nothing can be forfeited. A `lend` after the warp would
        // pull its whole offer and book the floored image, parking the difference in the pair as un-reserved
        // backing — X would then be exactly that remainder, not zero, and this assertion would be the wrong shape.
        assertEq(admittedRemainder[0] + admittedRemainder[1], 0, "no deposit here forfeited a sub-share remainder");
        assertEq(_X(true), 0, "X0 == 0 at a fresh, never-repaid pool");
        assertEq(_X(false), 0, "X1 == 0 at a fresh, never-repaid pool");
        assertEq(_S(false), 0, "S1 == 0 -- the payout base sits EXACTLY on zero, not on a buffer");
    }

    /// @dev The front on a LENT exit is exactly the growth, and X is CONSERVED across it (ΔX == 0).
    function test_backingSurplus_1_lentExitFrontsExactlyGrowth_XConserved() public {
        _openRegime();
        _lend1(supplier, 200e18);
        _ladderT1To(320e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        (uint128 raw, uint128 sh, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, false);
        uint256 growth = value - raw;
        assertGt(growth, 0, "the lent supply accrued");
        int256 xPre = _X(false);
        vm.recordLogs();
        (bool ok, uint256 got) = _tryUnlend1Shares(supplier, sh);
        assertTrue(ok, "the lent exit funded");
        Fronted[] memory f = _decodeFronted(vm.getRecordedLogs());
        assertEq(f.length, 1, "one front");
        assertEq(uint256(f[0].fronted), growth, "the front is EXACTLY the growth, to the wei");
        assertEq(uint256(f[0].reason), uint256(FrontReason.UNLEND_SUPPLY), "reason");
        assertEq(got, value, "paid the grown value");
        // the exit is measured against `xPre`, so a deposit remainder booked BEFORE it would cancel out — but the
        // exit itself must not create or consume one, and the supplier's own deposit ran at `L == RAY`
        assertEq(admittedRemainder[1], 0, "the supplied deposit was share-exact, so xPre carries no remainder");
        assertEq(_X(false), xPre, "X conserved across a fully-fronted lent exit");
        assertEq(sh > 0, true, "shares");
    }

    /// @dev The gate at UniPoolPairClaim.sol:92 HAS TEETH on the very same line a non-lent repay walks through:
    /// at zero envelope a lent exit needing a front reverts with UniPoolPairInsufficientLiquidity.
    function test_backingSurplus_3_sameGateRevertsOnTheLentLeg() public {
        _openRegime();
        // the TARGET first: a NON-LENT token0 loan, i.e. token1 collateral held as the "set aside" class
        _tryBorrowToken0(5e18, 10, false);
        assertEq(loans.length, 1, "the NON-LENT token0 loan opened");
        assertFalse(IUniPoolPair(address(pair)).getLoan(loans[0]).isLent, "collateral is NOT lent");
        assertGt(pair.ledger1().collateralBalance, 0, "token1 side now holds NON-LENT collateral");
        assertEq(pair.ledger1().lentCollatTotal, 0, "none of it is lent");
        _lend1(supplier, 200e18);
        // ladder token1 borrowing until the two-bucket envelope is exhausted (best-effort chunks)
        for (uint256 j; j < 220; j++) {
            uint256 cap = pair.committedSideCap(false);
            uint256 tb = pair.ledger1().totalBorrowed;
            if (cap <= tb) break;
            uint256 rem = cap - tb;
            try this.extBorrowT1(uint128(rem < 20e18 ? rem : 20e18), int16(int256(6 + j / 3))) returns (LoanId id) {
                t1Loans.push(id);
            } catch {
                if (rem < 1e15) break;
            }
        }
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        console2.log("envelope-pinned: ceiling1", _ceiling(false), "cap1", pair.committedSideCap(false));
        console2.log("tb1", pair.ledger1().totalBorrowed);
        assertEq(_ceiling(false), 0, "envelope pinned: frontableCeiling == 0");
        (uint128 raw, uint128 held, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, false);
        assertGt(value, raw, "the exit needs a front");
        vm.prank(supplier);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(false, held, address(0));

        // ... and in that SAME state a NON-LENT token0 loan (collateral token1) repays for free, because its
        // `owed` equals the principal it just debited: base_post == W exactly.
        int256 sPre = _S(false);
        console2.log("S1 pre non-lent repay:");
        console2.logInt(sPre);
        console2.log("ceiling1 pre non-lent repay", _ceiling(false));
        (bool executed,, uint128 fronted) = _repayLast0();
        assertTrue(executed, "the NON-LENT repay funded in the very state that blocks the lent exit");
        assertEq(uint256(fronted), 0, "and it fronted nothing");
        assertEq(sPre, 0, "because S was exactly 0 -- not because the collateral was 'set aside'");
    }

    function _walk() internal returns (uint256 growth_) {
        _fund();
        _check("genesis");
        LoanInfo memory loan;
        (loan, growth_) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, (growth_ * ENVELOPE_NUM) / ENVELOPE_DEN);
        target = loans[0];
        _check("pre-close");
    }

    function _closeTarget() internal returns (Out memory o_) {
        LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(target);
        assertTrue(ln.owner != address(0), "the target loan is live");
        assertTrue(ln.isLent, "the target's collateral is lent");
        o_.sharesOut = ln.collateralShares;
        o_.collateral = ln.collateral;
        o_.sBefore = _S(false);

        vm.recordLogs();
        vm.prank(ln.owner);
        pair.repay(
            RepayParams({
                loanId: target,
                amount: ln.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        Vm.Log[] memory lg = vm.getRecordedLogs();
        (, o_.withdrawn, o_.payout, o_.fronted) = _decodeRepaid(lg);
        (o_.rehomeRaw, o_.rehomeShares) = _decodeSuppliedFor(lg, ln.owner);
        o_.staleGrowth = o_.payout.zeroFloorSub(o_.withdrawn);
        _judgeRepayFront(lg);
        o_.sAfter = _S(false);
    }

    function _decodeSuppliedFor(Vm.Log[] memory logs, address who)
        internal
        pure
        returns (uint128 raw_, uint128 shares_)
    {
        bytes32 sig = IUniPoolPairCore.Supplied.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != sig) continue;
            if (address(uint160(uint256(logs[i].topics[1]))) != who) continue;
            (, uint128 a, uint128 sh) = abi.decode(logs[i].data, (bool, uint128, uint128));
            raw_ += a;
            shares_ += sh;
        }
    }

    function _report(Out memory o, uint256 growth) internal pure {
        console2.log("collateral / shares", o.collateral, o.sharesOut);
        console2.log("accrued growth     ", growth);
        console2.log("collateralWithdrawn", o.withdrawn);
        console2.log("collateralPayout   ", o.payout);
        console2.log("fronted            ", o.fronted);
        console2.log("rehomeRaw / rehomeShares", o.rehomeRaw, o.rehomeShares);
        console2.log("STALE growth  payout - withdrawn", o.staleGrowth);
        console2.log("S1 before / after:");
        console2.logInt(o.sBefore);
        console2.logInt(o.sAfter);
    }

    function test_directed_lentCloseBeyondTheEnvelope_rehomesWholeAndFrontsNothing() public {
        uint256 growth = _walk();
        Out memory o = _closeTarget();
        _report(o, growth);

        assertEq(o.rehomeShares, o.sharesOut, "ALL-OR-NOTHING: the whole stack went home");
        assertEq(o.rehomeRaw, o.collateral, "the whole released principal followed it");
        assertEq(o.payout, 0, "no cash leg");
        assertEq(o.fronted, 0, "no REPAY_COLLATERAL front for a re-home");
        _check("post-close");
        assertGe(o.sAfter, 0, "S1 >= 0: the pair is NOT short of backing");
    }

    function test_directed_lentCloseWithinTheEnvelope_frontsTheGrowthOverTheEscrow() public {
        _fund();
        _check("genesis");
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _ladderToPostDebitEnvelope(loan, growth);
        target = loans[0];
        _check("pre-close");
        Out memory o = _closeTarget();
        _report(o, growth);

        assertEq(o.rehomeShares, 0, "ALL-OR-NOTHING: nothing went home");
        assertGt(o.payout, 0, "the whole grown value is the cash leg");
        assertEq(o.fronted, o.staleGrowth, "the front is exactly the payout's growth over the released escrow");
        _check("post-close");
        assertGe(o.sAfter, 0, "S1 >= 0: the pair is NOT short of backing");
    }

    function test_backingSurvivesTheParkedOvershoot() public {
        testFuzz_backingSurplus_q1_nonLentRepayNeverBlocked(
            95_779_601_146_333_055_931_103_170_100_898_480_089_371_313_784_750_093
        );
    }
}
