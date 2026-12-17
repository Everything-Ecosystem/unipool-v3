// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm, console } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, FillTickParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { CapacityHintForge as Forge } from "../utils/CapacityHintForge.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPairViews;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;

contract CapInvariantHandler is Test {
    uint256 constant WAD = 1e18;

    UniPoolPairFillHarness internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;

    LoanId[] internal loans;
    uint256[] internal orderIds;

    uint256 public numBorrow;
    uint256 public numLend;
    uint256 public numLendShares;
    uint256 public numUnlend;
    uint256 public numUnlendAssets;
    uint256 public numLendCollat;
    uint256 public numLendCollatRefused;
    uint256 public numUnlendCollat;
    uint256 public numCancel;
    uint256 public numRepay;
    uint256 public numFill;
    uint256 public numPlace;
    uint256 public numFrontObserved;
    uint256 public numHintedBorrow;
    uint256 public numHintedBorrowBooked;
    uint256 public numHintedPlace;
    uint256 public numHintedPlaceBooked;
    uint256 public hintMismatches;
    uint256 public numLentExitGated;
    uint256 public maxUtil0Bps;
    uint256 public maxUtil1Bps;
    uint256 public maxFront0;
    uint256 public maxFront1;

    /// @notice Capacity excess (`gross − sideCap`, zero-floored) sampled AFTER the entry preamble's liquidation and
    /// BEFORE the call's voluntary leg: the baseline that leg is held to.
    uint256 public excess0Mid;
    uint256 public excess1Mid;
    /// @notice On a leg that credited a supply position (a re-home), what the side's lent order and lent collateral
    /// buckets shed beyond that credit: the rounding cut the credit keeps out of `supplyBalance`, left in the pair.
    /// With `lendBorrowBps <= BPS` the cap moves by at most this, the one widening a leg may make; zero on a leg
    /// that credits no position, so a gated exit that leaves its raw in the pair (`unlendCollateral`) gets none.
    uint256 public rehomeCut0;
    uint256 public rehomeCut1;
    uint256 public maxRehomeCut;
    uint256 internal lentHeld0Mid;
    uint256 internal lentHeld1Mid;
    uint256 internal supplied0Mid;
    uint256 internal supplied1Mid;
    /// @notice Whether a liquidation committed DURING the voluntary leg (a parked backlog the explicit stabilize
    /// could not drain). The regime assertion stands down for that call — liquidation is allowed to breach.
    bool public sawLiquidation;
    /// @notice Whether every action settles pending liquidations FIRST, so the voluntary leg is measured alone.
    bool public stabilizeFirst;
    uint256 public numStabilized;
    uint256 public numRegimeChecked;
    uint256 public numRegimeStoodDown;

    constructor(UniPoolPairFillHarness _pair, MockERC20 _t0, MockERC20 _t1) {
        pair = _pair;
        token0 = _t0;
        token1 = _t1;
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function _record() internal {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        uint256 c0 = pair.committedSideCap(true);
        uint256 c1 = pair.committedSideCap(false);
        if (c0 > 0) {
            uint256 u = (l0.totalBorrowed + l0.frontedYield) * 10_000 / c0;
            if (u > maxUtil0Bps) maxUtil0Bps = u;
        }
        if (c1 > 0) {
            uint256 u = (l1.totalBorrowed + l1.frontedYield) * 10_000 / c1;
            if (u > maxUtil1Bps) maxUtil1Bps = u;
        }
        if (l0.frontedYield > 0 || l1.frontedYield > 0) numFrontObserved++;
        if (l0.frontedYield > maxFront0) maxFront0 = l0.frontedYield;
        if (l1.frontedYield > maxFront1) maxFront1 = l1.frontedYield;
    }

    /// @notice Settle pending liquidations, sample the excess baseline, then arm the log capture for the leg.
    modifier act() {
        _pre();
        _;
        _post();
    }

    function _pre() internal {
        if (stabilizeFirst) {
            // attribute the liquidation to ITSELF: after this the entry preambles have nothing left to settle, so
            // whatever the excess does next belongs to the voluntary leg
            (bool ok,) = address(pair).call(abi.encodeWithSignature("liquidate()"));
            if (ok) numStabilized++;
        }
        (excess0Mid, excess1Mid) = excessNow();
        (lentHeld0Mid, supplied0Mid) = _lentHeldAndSupplied(true);
        (lentHeld1Mid, supplied1Mid) = _lentHeldAndSupplied(false);
        vm.recordLogs();
    }

    function _post() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool liq;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == IUniPoolPairCore.LiquidationCommitted.selector) {
                liq = true;
                break;
            }
        }
        sawLiquidation = liq;
        rehomeCut0 = _rehomeCut(true, lentHeld0Mid, supplied0Mid);
        rehomeCut1 = _rehomeCut(false, lentHeld1Mid, supplied1Mid);
        if (!liq) {
            if (rehomeCut0 > maxRehomeCut) maxRehomeCut = rehomeCut0;
            if (rehomeCut1 > maxRehomeCut) maxRehomeCut = rehomeCut1;
        }
        if (liq) numRegimeStoodDown++;
        else numRegimeChecked++;
        _record();
    }

    /// @notice The live capacity excess per side: `max(0, totalBorrowed + frontedYield − sideCap)`.
    function excessNow() public view returns (uint256 excess0_, uint256 excess1_) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        uint256 gross0 = l0.totalBorrowed + l0.frontedYield;
        uint256 gross1 = l1.totalBorrowed + l1.frontedYield;
        uint256 cap0 = pair.committedSideCap(true);
        uint256 cap1 = pair.committedSideCap(false);
        excess0_ = gross0 > cap0 ? gross0 - cap0 : 0;
        excess1_ = gross1 > cap1 ? gross1 - cap1 : 0;
    }

    function _lentHeldAndSupplied(bool isToken0) internal view returns (uint256 lentHeld_, uint256 supplied_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        lentHeld_ = uint256(l.lentOrderTotal) + l.lentCollatTotal;
        supplied_ = l.supplyBalance;
    }

    function _rehomeCut(bool isToken0, uint256 lentHeldMid, uint256 suppliedMid) internal view returns (uint256) {
        (uint256 lentHeld, uint256 supplied) = _lentHeldAndSupplied(isToken0);
        uint256 credited = supplied > suppliedMid ? supplied - suppliedMid : 0;
        if (credited == 0) return 0;
        uint256 shed = lentHeldMid > lentHeld ? lentHeldMid - lentHeld : 0;
        return shed > credited ? shed - credited : 0;
    }

    function setStabilizeFirst(bool on) external {
        stabilizeFirst = on;
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _validTick(bool isToken0, int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        IUniPoolPair ip = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = ip.getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 m = isToken0 ? ip.getInterestMultiplier0() : ip.getInterestMultiplier1();
        tick_ = ip.calcTickAtPrice(price, m, ip.previewYieldAccumulator(isToken0), true) + ip.getTickBuffer() + margin;
    }

    /// @dev `collateralLent` is a POST-borrow opt-in now: `borrow` admits pure custody, and
    /// {IUniPoolPairCore.lendCollateral} is a second call with its own parked fence and all-or-nothing budget gate.
    /// It gets its own try/catch — a refusal must leave a live NON-LENT loan behind rather than killing the run —
    /// and its successes are counted, so `numLendCollat` proves the driver still reaches the lent state.
    function _tryBorrowOne(bool isToken0, uint128 amount, int16 margin, bool collateralLent) internal {
        if (amount == 0) return;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: amount, liquidationTick: _validTick(isToken0, margin), maxCollateralIn: type(uint128).max
            }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loans.push(id);
            numBorrow++;
            if (collateralLent) {
                try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory lbBatch2) {
                    LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
                    numLendCollat++;
                } catch {
                    numLendCollatRefused++;
                }
            }
        } catch { }
    }

    function h_borrow(uint256 amtSeed, uint256 marginSeed, bool isToken0, bool collateralLent) external act {
        _tryBorrowOne(
            isToken0, uint128(bound(amtSeed, 1e15, 200e18)), int16(int256(bound(marginSeed, 1, 40))), collateralLent
        );
    }

    function h_borrowLadder(uint256 targetSeed, bool isToken0, bool collateralLent) external act {
        IUniPoolPair ip = IUniPoolPair(address(pair));
        uint256 cap = ip.getSideCap(isToken0);
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 target = bound(targetSeed, l.totalBorrowed + l.frontedYield, cap + 30e18);
        for (uint256 k = 0; k < 70; k++) {
            Ledger memory lc = isToken0 ? pair.ledger0() : pair.ledger1();
            uint256 cur = lc.totalBorrowed + lc.frontedYield;
            if (cur >= target) break;
            uint256 remaining = target - cur;
            _tryBorrowOne(
                isToken0, uint128(remaining < 25e18 ? remaining : 25e18), int16(int256(6 + k)), collateralLent
            );
        }
    }

    function h_lend(bool isToken0, uint256 amtSeed) external act {
        try pair.lendAssets(isToken0, uint128(bound(amtSeed, 1e15, 400e18)), address(0)) {
            numLend++;
        } catch { }
    }

    function h_lendShares(bool isToken0, uint256 shareSeed) external act {
        try pair.lendShares(isToken0, uint128(bound(shareSeed, 1e15, 400e18)), address(0)) {
            numLendShares++;
        } catch { }
    }

    function h_unlend(bool isToken0, uint256 shareSeed) external act {
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(address(this), isToken0);
        if (held == 0) return;
        try pair.unlendShares(isToken0, uint128(bound(shareSeed, 1, held)), address(0)) {
            numUnlend++;
        } catch {
            numLentExitGated++;
        }
    }

    function h_unlendAssets(bool isToken0, uint256 amtSeed) external act {
        (uint128 raw,, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(address(this), isToken0);
        if (raw == 0 || value == 0) return;
        try pair.unlendAssets(isToken0, uint128(bound(amtSeed, 1, value)), address(0)) {
            numUnlendAssets++;
        } catch {
            numLentExitGated++;
        }
    }

    function h_placeOrder(bool inputIsToken0, uint256 tickSeed, uint256 amtSeed, bool wantsLent) external act {
        int24 spot = _spotTick();
        int24 tick = spot + int16(int256(bound(tickSeed, 0, 20))) - 10;
        try pair.placeOrder(inputIsToken0, tick, uint128(bound(amtSeed, 1e15, 200e18)), wantsLent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderIds.push(id);
            numPlace++;
        } catch { }
    }

    function h_cancelOrder(uint256 idxSeed) external act {
        if (orderIds.length == 0) return;
        uint256 id = orderIds[bound(idxSeed, 0, orderIds.length - 1)];
        try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            numCancel++;
        } catch { }
    }

    function h_repay(uint256 idxSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[i]);
        if (loan.owner == address(0)) return;
        RepayParams memory lbRepay3 = RepayParams({
            loanId: loans[i],
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay3, LoanBook.batchOf(address(pair), lbRepay3.loanId)) returns (
            bool, uint256, bytes memory lbBatch3
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch3);
            numRepay++;
        } catch { }
    }

    function h_unlendCollateral(uint256 idxSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        try pair.unlendCollateral(loans[i], LoanBook.batchOf(address(pair), loans[i])) returns (bytes memory lbBatch4) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
            numUnlendCollat++;
        } catch { }
    }

    function h_fillTick(uint256 tickSeed, uint256 amtSeed, bool isToken0Out) external act {
        int24 spot = _spotTick();
        int24 tick = spot + int16(int256(bound(tickSeed, 0, 20))) - 10;
        try pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out,
                tick: tick,
                amountIn: uint128(bound(amtSeed, 1e15, 100e18)),
                amountOut: 0,
                to: address(this)
            })
        ) {
            numFill++;
        } catch { }
    }

    function h_warp(uint256 dtSeed) external act {
        vm.warp(vm.getBlockTimestamp() + bound(dtSeed, 1 hours, 60 days));
    }

    function _model() internal view returns (IUniPoolCapacityModelCurve model_) {
        model_ = IUniPoolCapacityModelCurve(address(IUniPoolPair(address(pair)).getCapacityModel()));
    }

    function _query(bytes memory viewCall) internal returns (bool found_, bytes memory ctx_) {
        address model = address(_model());
        bytes memory code = model.code;
        vm.etch(model, hex"366000600037366000fd");
        (bool ok, bytes memory ret) = address(pair).staticcall(viewCall);
        vm.etch(model, code);
        if (ok || ret.length < 4) return (false, ctx_);
        ctx_ = new bytes(ret.length - 4);
        for (uint256 i; i < ctx_.length; ++i) {
            ctx_[i] = ret[i + 4];
        }
        found_ = true;
    }

    function _nudged(uint256 legs, uint256 seed) internal pure returns (uint256 out_) {
        out_ = legs;
        for (uint256 leg; leg < 4; ++leg) {
            uint256 k0 = Forge.lane(legs, leg);
            if (k0 == 0) continue;
            uint256 step = 1 << ((seed >> (8 * leg)) % 57);
            uint256 k = (seed >> (64 + leg)) & 1 == 1
                ? FixedPointMathLib.min(k0 + step, type(uint64).max)
                : (k0 > step ? k0 - step : 1);
            out_ = Forge.withLane(out_, leg, k);
        }
    }

    function _borrowLegs(bool isToken0, int24 tick, uint256 seed) internal returns (uint256 legs_) {
        uint256 mode = seed % 7;
        if (mode == 0) return uint256(keccak256(abi.encode(seed)));
        (bool found, bytes memory raw) = _query(
            abi.encodeCall(IUniPoolPairViews.getAvailableBorrow, (tick + (mode == 1 ? int24(1) : int24(0)), isToken0))
        );
        if (!found) return seed;
        ICapacityModel.BorrowCapacityContext memory ctx = abi.decode(raw, (ICapacityModel.BorrowCapacityContext));
        try _model().curveBorrowHints(ctx) returns (uint256 h) {
            legs_ = h;
        } catch {
            return seed;
        }
        if (mode == 2) legs_ = _nudged(legs_, seed >> 8);
        else if (mode == 3) legs_ = Forge.borrowWindowLegs(ctx, int256(bound(seed >> 8, 0, 6e18)) - 2e18);
        else if (mode == 4 && (seed >> 8) % 8 == 0) legs_ = Forge.forgedBorrowLegs(_model(), ctx, legs_);
    }

    function _orderLegs(bool inputIsToken0, int24 tick, uint256 seed) internal returns (uint256 legs_) {
        uint256 mode = seed % 7;
        if (mode == 0) return uint256(keccak256(abi.encode(seed)));
        (bool found, bytes memory raw) = _query(
            abi.encodeCall(
                IUniPoolPairViews.getAvailableLentOrder, (tick + (mode == 1 ? int24(1) : int24(0)), inputIsToken0)
            )
        );
        if (!found) return seed;
        ICapacityModel.OrderCapacityContext memory ctx = abi.decode(raw, (ICapacityModel.OrderCapacityContext));
        try _model().curveOrderHints(ctx) returns (uint256 h) {
            legs_ = h;
        } catch {
            return seed;
        }
        if (mode == 2) legs_ = _nudged(legs_, seed >> 8);
        else if (mode == 3) legs_ = Forge.orderWindowLegs(ctx, int256(bound(seed >> 8, 0, 6e18)) - 2e18);
        else if (mode == 4 && (seed >> 8) % 8 == 0) legs_ = Forge.forgedOrderLegs(_model(), ctx, legs_);
    }

    function _hint(bool isOrder, bool isToken0, int24 tick, uint256 legs)
        internal
        pure
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints_[0] =
            IUniPoolCapacityModelCurve.CapacityHint({ isOrder: isOrder, isToken0: isToken0, tick: tick, legs: legs });
    }

    function _sized(uint256 max, uint256 seed, uint256 notch) internal pure returns (uint128 amount_) {
        uint256 mode = seed % 4;
        if (mode == 0) return uint128(max);
        if (mode == 1) return uint128(max + notch);
        if (mode == 2) return uint128(max / 2);
        amount_ = uint128(bound(seed >> 2, 1e15, 200e18));
    }

    function _digest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(
            abi.encode(pair.ledger0(), pair.ledger1(), token0.balanceOf(address(pair)), token1.balanceOf(address(pair)))
        );
    }

    struct Twin {
        bool ok;
        bytes ret;
        bytes32 digest;
    }

    function _differs(Twin memory u, Twin memory h) internal pure returns (bool differs_) {
        differs_ = u.ok != h.ok || keccak256(u.ret) != keccak256(h.ret) || u.digest != h.digest;
    }

    function _borrowOnce(BorrowParams memory bp, IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
        internal
        returns (Twin memory t_)
    {
        if (hints.length != 0) _model().setCapacityHints(address(pair), hints);
        try pair.borrow(bp) returns (LoanId id, uint128 collateral, bytes memory lbBatch5) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
            t_.ok = true;
            t_.ret = abi.encode(id, collateral, IUniPoolPair(address(pair)).getLoan(id));
        } catch (bytes memory reason) {
            t_.ret = reason;
        }
        t_.digest = _digest();
    }

    function _borrowParamsAt(bool isToken0, int24 tick, uint128 amount)
        internal
        view
        returns (BorrowParams memory bp_)
    {
        bp_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
    }

    function h_borrowHinted(uint256 amtSeed, uint256 marginSeed, bool isToken0, uint256 hintSeed) external act {
        int24 tick = _validTick(isToken0, int16(int256(bound(marginSeed, 1, 40))));
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, isToken0);
        BorrowParams memory bp =
            _borrowParamsAt(isToken0, tick, _sized(FixedPointMathLib.min(onTick, inRange), amtSeed, 1));
        if (bp.loanParams.amountOut == 0) return;
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
            _hint(false, isToken0, tick, _borrowLegs(isToken0, tick, hintSeed));
        uint256 snap = vm.snapshotState();
        Twin memory u = _borrowOnce(bp, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        vm.getRecordedLogs();
        vm.revertToState(snap);
        Twin memory h = _borrowOnce(bp, hints);
        ++numHintedBorrow;
        if (_differs(u, h)) ++hintMismatches;
        if (!h.ok) return;
        ++numHintedBorrowBooked;
        LoanId id = abi.decode(h.ret, (LoanId));
        loans.push(id);
    }

    function _placeOnce(
        bool inputIsToken0,
        int24 tick,
        uint128 amount,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints
    ) internal returns (Twin memory t_) {
        if (hints.length != 0) _model().setCapacityHints(address(pair), hints);
        try pair.placeOrder(inputIsToken0, tick, amount, true, address(0)) returns (
            uint256 id, uint128 escrowed, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            t_.ok = true;
            t_.ret = abi.encode(id, escrowed, IUniPoolPair(address(pair)).getOrder(id));
        } catch (bytes memory reason) {
            t_.ret = reason;
        }
        t_.digest = _digest();
    }

    function _orderTarget(bool inputIsToken0, uint256 tickSeed, uint256 amtSeed)
        internal
        view
        returns (int24 tick_, uint128 amount_)
    {
        int24 away = int24(int256(bound(tickSeed, 1, 10)));
        tick_ = inputIsToken0 ? _spotTick() - away : _spotTick() + away;
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick_, inputIsToken0);
        uint256 max = FixedPointMathLib.min(onTick, inRange);
        amount_ = _sized(max, amtSeed, max / 1000 + 1);
    }

    function h_placeOrderHinted(bool inputIsToken0, uint256 tickSeed, uint256 amtSeed, uint256 hintSeed) external act {
        (int24 tick, uint128 amount) = _orderTarget(inputIsToken0, tickSeed, amtSeed);
        if (amount == 0) return;
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
            _hint(true, inputIsToken0, tick, _orderLegs(inputIsToken0, tick, hintSeed));
        uint256 snap = vm.snapshotState();
        Twin memory u = _placeOnce(inputIsToken0, tick, amount, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        vm.getRecordedLogs();
        vm.revertToState(snap);
        Twin memory h = _placeOnce(inputIsToken0, tick, amount, hints);
        ++numHintedPlace;
        if (_differs(u, h)) ++hintMismatches;
        if (!h.ok) return;
        ++numHintedPlaceBooked;
        orderIds.push(abi.decode(h.ret, (uint256)));
    }
}

/// @title Stateful invariant: no VOLUNTARY action ever widens the capacity excess.
/// @notice `sideCap = borrowLimitBps·pricingReserve + lendBorrowBps·(lentOrderTotal + lentCollatTotal +
/// supplyBalance)` — the P1-hard two-bucket cap; `gross = totalBorrowed + frontedYield`.
///
/// `gross <= sideCap` is a per-call ADMISSION GATE, never a maintained invariant —
/// {UniPoolPairAvailability._calcSideCap} says so in-line. TWO paths are allowed to open a `gross > sideCap`
/// regime, and this suite must not accuse a voluntary action of what they did:
///
///  * LIQUIDATION — it charges a REALIZED loss against `pricingReserve`
///    ({UniPoolPairLiquidate._chargeDeadSupplierInterest}: supplier interest already credited to lenders that the
///    defaulted borrower will never pay). Clearing principal `P` RETURNS `(BPS − borrowLimitBps)/BPS · P` of
///    headroom, while absorbing a loss `W` DESTROYS `borrowLimitBps/BPS · W` of it against zero debt — so the
///    regime opens whenever `W·borrowLimitBps > P·(BPS − borrowLimitBps)`. It cannot be gated: refusing to
///    liquidate leaves the default to rot. The handler call that merely ran the preamble is not to blame: EVERY entry
/// point runs `liquidateUntilStable` inline, so excluding the `liquidate` selector from the handler would exclude
/// nothing. * SWAP — it consumes the `BPS − borrowLimitBps` reserve floor and the `BPS − lendBorrowBps` lent
/// floor,
///    which exist precisely so a side at 100% utilization never freezes (anti liquidation-deadlock). A swap takes
///    no leverage and fronts no cash: it pays for what it removes.
///
/// EVERY other path that drains the lent bucket must return its capacity, and does — only the REMEDY differs:
/// `unlend` / `unlendCollateral` REVERT ({UniPoolPairClaim._requireLentExitCapacity}, read
/// post-debit and post-front); a LENT `fillTick` CLAMPS to `capacityBudget = sideCap − gross`, charging its front
/// 1:1 and its exiting lent principal at `lendBorrowBps` ({UniPoolPairSweep} `_lentDeliveryCap` /
/// `_consumeFillBudgets`) — a NON-lent fill is capacity-free and never blocks, it draws the physical `deadBudget`
/// only; and `repay` and a lent `cancelOrder` are never blocked — past the cap they RE-HOME the released lent stack
/// into the owner's supply position, cap-neutral up to the credit's rounding cut, because killing debt is the only
/// pressure that heals the regime.
///
/// So the property asserted is the one the gates actually promise: each handler call settles pending liquidations
/// FIRST (attributing them to themselves), samples the excess, then runs its voluntary leg — and that leg must
/// never widen the excess on either side past a re-home credit's rounding cut ({CapInvariantHandler.rehomeCut0}).
/// Where `gross <= sideCap` held going in, the assertion degenerates to the
/// hard gate. A call whose leg still commits a liquidation (a parked backlog the explicit settle could not drain)
/// stands the assertion down. `afterInvariant` prints how often it was live, so the run is non-vacuous.
contract UniPoolPairCapInvariantTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    CapInvariantHandler internal handler;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp);
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);

        handler = new CapInvariantHandler(pair, token0, token1);
        // settle pending liquidations BEFORE each voluntary leg, so the leg is the only thing under test
        handler.setStabilizeFirst(true);

        bytes4[] memory sel = new bytes4[](22);
        sel[0] = CapInvariantHandler.h_borrowLadder.selector;
        sel[1] = CapInvariantHandler.h_borrow.selector;
        sel[2] = CapInvariantHandler.h_borrow.selector;
        sel[3] = CapInvariantHandler.h_lend.selector;
        sel[4] = CapInvariantHandler.h_lend.selector;
        sel[5] = CapInvariantHandler.h_unlend.selector;
        sel[6] = CapInvariantHandler.h_unlend.selector;
        sel[7] = CapInvariantHandler.h_placeOrder.selector;
        sel[8] = CapInvariantHandler.h_cancelOrder.selector;
        sel[9] = CapInvariantHandler.h_repay.selector;
        sel[10] = CapInvariantHandler.h_repay.selector;
        sel[11] = CapInvariantHandler.h_unlendCollateral.selector;
        sel[12] = CapInvariantHandler.h_unlendCollateral.selector;
        sel[13] = CapInvariantHandler.h_fillTick.selector;
        sel[14] = CapInvariantHandler.h_warp.selector;
        sel[15] = CapInvariantHandler.h_warp.selector;
        sel[16] = CapInvariantHandler.h_warp.selector;
        sel[17] = CapInvariantHandler.h_lendShares.selector;
        sel[18] = CapInvariantHandler.h_unlendAssets.selector;
        sel[19] = CapInvariantHandler.h_borrowHinted.selector;
        sel[20] = CapInvariantHandler.h_borrowHinted.selector;
        sel[21] = CapInvariantHandler.h_placeOrderHinted.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sel }));
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 100
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_noVoluntaryActionWidensTheCapacityExcess() public view {
        assertEq(handler.hintMismatches(), 0, "a hinted gate booked differently from the unhinted one");
        // a leg that still committed a liquidation is out of scope: liquidation MAY breach (see the docblock)
        if (handler.sawLiquidation()) return;
        (uint256 excess0, uint256 excess1) = handler.excessNow();
        assertLe(
            excess0,
            handler.excess0Mid() + handler.rehomeCut0(),
            "token0: a voluntary action widened the capacity excess"
        );
        assertLe(
            excess1,
            handler.excess1Mid() + handler.rehomeCut1(),
            "token1: a voluntary action widened the capacity excess"
        );
    }

    function afterInvariant() external view {
        // NB: the fuzzer resets handler storage between runs, so these are the LAST run's counters
        // (100 runs x depth 120 == 12000 calls, but numStabilized tops out at 120), not campaign totals
        console.log("=== voluntary-action coverage (proves the fuzz was not vacuous) ===");
        console.log("borrow ok   :", handler.numBorrow());
        console.log("lend ok     :", handler.numLend());
        console.log("lendShares  :", handler.numLendShares());
        console.log("unlend ok   :", handler.numUnlend());
        console.log("unlendAssets:", handler.numUnlendAssets());
        console.log("lendCollat  :", handler.numLendCollat());
        console.log("lendCollat refused:", handler.numLendCollatRefused());
        console.log("unlendCollat:", handler.numUnlendCollat());
        console.log("placeOrder  :", handler.numPlace());
        console.log("cancel ok   :", handler.numCancel());
        console.log("repay ok    :", handler.numRepay());
        console.log("fillTick ok :", handler.numFill());
        console.log("lentExit gated (revert=gate bind):", handler.numLentExitGated());
        console.log("max re-home cut (wei):", handler.maxRehomeCut());
        console.log("states with front>0:", handler.numFrontObserved());
        console.log("max fronted0:", handler.maxFront0());
        console.log("max fronted1:", handler.maxFront1());
        console.log("max util0 bps (<=10000 == cap held):", handler.maxUtil0Bps());
        console.log("max util1 bps (<=10000 == cap held):", handler.maxUtil1Bps());
        console.log("regime checks LIVE (voluntary-only legs):", handler.numRegimeChecked());
        console.log("regime checks stood down (leg liquidated):", handler.numRegimeStoodDown());
        console.log("explicit pre-action settles:", handler.numStabilized());
        console.log("hinted borrows (booked):", handler.numHintedBorrow(), handler.numHintedBorrowBooked());
        console.log("hinted lent placements (booked):", handler.numHintedPlace(), handler.numHintedPlaceBooked());
        console.log("hinted vs unhinted mismatches:", handler.hintMismatches());
    }

    /// @notice The regime, pinned deterministically: the recorded counterexample without the corpus.
    /// @dev Proves the `gross > sideCap` regime is opened by the LIQUIDATION that `unlend`'s preamble runs — not
    /// by `unlend` — and that the regime is INERT: no voluntary action can consume the over-region.
    function test_regression_theLiquidationPreambleOpensTheRegimeNotTheVoluntaryLeg() public {
        // reproduce the ORIGINAL shape: let the liquidation hide inside the voluntary call's preamble
        handler.setStabilizeFirst(false);

        // three token0 lenders fill the lendable bucket, a borrower ladders token0 up against the gate
        handler.h_lend(
            true, 2_510_631_466_169_586_810_592_795_031_362_302_308_005_912_348_496_712_367_433_980_403_842_364_658
        );
        handler.h_lend(true, 9046);
        handler.h_lend(true, 15_249_251_700_309_355_227_923_882_001_748_855_547_601_674);
        handler.h_borrow(0, 1_014_312_500_907_654_248_111, true, true);
        handler.h_borrowLadder(16, true, true);
        handler.h_lend(false, 4684);

        // the ladder stops AT the gate ({UniPoolPairBorrow} `sideCap.saturatingSub(gross)`): the cap holds
        (uint256 excess0, uint256 excess1) = handler.excessNow();
        assertEq(excess0, 0, "token0: the borrow gate admitted a ladder past the cap");
        assertEq(excess1, 0, "token1: the borrow gate admitted a ladder past the cap");

        // ~88.5 days with nobody touching the pool. Interest compounds off-ledger: accrual is lazy, so neither
        // operand of the gate can move until the next transaction posts it.
        uint256 grossBefore = _gross(true);
        // the rate ceiling saturates at MAX_INTEREST_RATE_BPS, so the ladder needs ~20x the original ~88.5 days to
        // reach the multiplier that moves the liquidation clock onto it; `h_warp` bounds a single step, so the
        // counterexample's own step sequence is replayed rather than re-seeded
        for (uint256 i; i < 20; ++i) {
            handler.h_warp(900_000_000_000_000_000_000);
            handler.h_warp(4_987_562_112_089_027);
            handler.h_warp(14);
        }
        (excess0,) = handler.excessNow();
        assertEq(excess0, 0, "a warp writes no storage: the excess cannot move");
        assertEq(_gross(true), grossBefore, "a warp writes no storage: gross cannot move");

        // a token1 supplier withdraws — an action with no token0 position and no token0 gate. Its preamble
        // ({UniPoolPairSupply} `updateState` + `liquidateUntilStable`) settles the ladder and charges the dead
        // supplier interest against `pricingReserve`, which is what opens the regime on token0.
        handler.h_unlend(false, 168_822_842_556_484_086_149_398_373_349_915_092_681);
        assertTrue(handler.sawLiquidation(), "the unlend preamble was expected to commit a liquidation");
        (excess0,) = handler.excessNow();
        assertGt(excess0, 0, "the liquidation was expected to open the >100% regime on token0");

        // and the regime is INERT: the borrow gate floors at zero, so nothing can be borrowed into it
        uint256 borrowsBefore = handler.numBorrow();
        handler.h_borrow(0, 5, true, true);
        assertEq(handler.numBorrow(), borrowsBefore, "a borrow was admitted while gross > sideCap");
    }

    /// @notice COVERAGE FLOOR, off the fuzzer so it cannot flake: the handler still reaches the LENT-collateral
    /// state. Opting in is a second call now, with a parked fence and an all-or-nothing budget gate of its own, so
    /// a handler that merely ASKS for lent collateral can quietly produce an all-custody book — and then
    /// `h_unlendCollateral`, the cap gate's only lent-collateral EXIT, becomes a no-op and the invariant above
    /// stops covering it. This pins that the lent branch lands, and that the exit it feeds runs.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_driverStillReachesTheLentCollateralState() public {
        handler.setStabilizeFirst(true);
        handler.h_lend(true, 60e18);
        handler.h_lend(false, 60e18);
        for (uint256 i; i < 6; i++) {
            handler.h_borrow(uint256(keccak256(abi.encode("amt", i))), i, i % 2 == 0, true);
        }
        assertGt(handler.numBorrow(), 0, "the driver could not open a loan at all");
        assertGt(handler.numLendCollat(), 0, "no borrow reached the LENT-collateral state");
        assertEq(
            handler.numLendCollatRefused(),
            handler.numBorrow() - handler.numLendCollat(),
            "every borrow that did not reach the lent state was REFUSED, not skipped"
        );
        assertGt(pair.ledger0().lentCollatTotal + pair.ledger1().lentCollatTotal, 0, "and it occupies a budget");

        // and the exit the cap invariant actually gates is reachable from that state
        for (uint256 i; i < 6; i++) {
            handler.h_unlendCollateral(i);
        }
        assertGt(handler.numUnlendCollat(), 0, "the lent-collateral EXIT never ran: the gate is uncovered");
    }

    function _gross(bool isToken0) internal view returns (uint256 gross_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        gross_ = l.totalBorrowed + l.frontedYield;
    }
}
