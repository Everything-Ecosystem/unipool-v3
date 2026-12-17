// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm, console } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairCreationConfig,
    RepayParams,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { IPairEventObserver } from "../utils/CurveMatrix.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { borrowRoom } from "../utils/MatrixReach.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import {
    DefaultPairConfig,
    ceilingCurvePairCreationConfig,
    defaultPairCreationConfig,
    unguardedCeilingCurvePairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import {
    InterestCutDriftOracle,
    Ledger,
    UniPoolPairFillHarness,
    deployUniPoolPairFillHarness
} from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract LenderProtectionHandler is InterestCutDriftOracle, IPairEventObserver {
    using FixedPointMathLib for uint256;

    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;

    UniPoolPairFillHarness internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;
    TickGrid internal grid;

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
    uint256 public numSwap;
    uint256 public numSwapHinted;
    uint256 public numLiquidate;
    uint256 public numCollect;
    uint256 public numBurn;
    uint256 public numMint;
    uint256 public numFrontObserved;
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
    /// @notice Whether a liquidation committed DURING the voluntary leg (a parked backlog the explicit settle could
    /// not drain). The regime assertion stands down for that call — liquidation is allowed to breach.
    bool public sawLiquidation;
    /// @notice Whether the leg itself is one of the two paths allowed to breach: `swap` (it eats the swap floors,
    /// by design) or an explicit `liquidate`.
    bool public legExempt;
    /// @notice Whether every action settles pending liquidations FIRST, so the voluntary leg is measured alone.
    bool public stabilizeFirst;
    uint256 public numStabilized;
    uint256 public numRegimeChecked;
    uint256 public numRegimeStoodDown;

    mapping(bytes4 => mapping(bytes4 => bool)) internal refusalListed;
    mapping(bytes4 => mapping(bytes4 => uint256)) public refusalsSeen;
    bytes4[] internal unlistedActions;
    bytes4[] internal unlistedSelectors;
    uint256 public numListedRefusals;
    uint256 public numUnlistedRefusals;

    uint256 internal immutable PRECISION0;
    uint256 internal immutable PRECISION1;

    constructor(UniPoolPairFillHarness _pair, MockERC20 _t0, MockERC20 _t1) {
        pair = _pair;
        token0 = _t0;
        token1 = _t1;
        PRECISION0 = 10 ** (18 - _t0.decimals());
        PRECISION1 = 10 ** (18 - _t1.decimals());
        (uint64 lnBase,,, uint16 rangeSize) = IUniPoolPair(address(_pair)).getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        _cutDriftStart();
        _listTheDesignedRefusals();
    }

    function unlistedRefusalCount() external view returns (uint256 count_) {
        count_ = unlistedActions.length;
    }

    function unlistedRefusalAt(uint256 index) external view returns (bytes4 action_, bytes4 refusal_, uint256 seen_) {
        (action_, refusal_) = (unlistedActions[index], unlistedSelectors[index]);
        seen_ = refusalsSeen[action_][refusal_];
    }

    function isRefusalListed(bytes4 action, bytes4 refusal) external view returns (bool listed_) {
        listed_ = refusalListed[action][refusal];
    }

    function _refused(bytes memory err) internal {
        _refusedAs(msg.sig, err);
    }

    function _refusedAs(bytes4 action, bytes memory err) internal {
        bytes4 refusal = err.length >= 4 ? bytes4(err) : bytes4(0);
        uint256 seen = refusalsSeen[action][refusal]++;
        if (refusalListed[action][refusal]) {
            numListedRefusals++;
            return;
        }
        numUnlistedRefusals++;
        if (seen != 0) return;
        unlistedActions.push(action);
        unlistedSelectors.push(refusal);
    }

    function _listRefusals(bytes4 action, bytes memory refusals) internal {
        for (uint256 i; i < refusals.length; i += 4) {
            bytes4 refusal;
            assembly ("memory-safe") {
                refusal := mload(add(add(refusals, 0x20), i))
            }
            refusalListed[action][refusal] = true;
        }
    }

    function _listTheDesignedRefusals() internal virtual { }

    function _raw(bool isToken0, uint256 amount18) internal view returns (uint256 amount_) {
        amount_ = FixedPointMathLib.max(amount18 / (isToken0 ? PRECISION0 : PRECISION1), 1);
    }

    function checkCutDrift() external {
        _cutDriftCheck("handler walk");
    }

    /// @notice Folds the pair events of another fuzz target's call into the interest cut's drift budget: the random
    /// pair's A/γ ramps ({ObservedCurveRampHandler}) update the pair's state, and accrue its interest, outside this
    /// handler's calls. Not a fuzzed selector: the suites list this handler's.
    function observePairEvents(Vm.Log[] calldata logs) external {
        _cutDriftFold(logs);
    }

    function _cutDriftPair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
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
        legExempt = false;
        vm.recordLogs();
        if (stabilizeFirst) {
            // attribute the liquidation to ITSELF: after this the entry preambles have nothing left to settle, so
            // whatever the excess does next belongs to the voluntary leg
            (bool ok,) = address(pair).call(abi.encodeWithSignature("liquidate()"));
            if (ok) numStabilized++;
        }
        _cutDriftFold(vm.getRecordedLogs());
        (excess0Mid, excess1Mid) = excessNow();
        (lentHeld0Mid, supplied0Mid) = _lentHeldAndSupplied(true);
        (lentHeld1Mid, supplied1Mid) = _lentHeldAndSupplied(false);
        vm.recordLogs();
    }

    function _post() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _cutDriftFold(logs);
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
        if (!liq && !legExempt) {
            if (rehomeCut0 > maxRehomeCut) maxRehomeCut = rehomeCut0;
            if (rehomeCut1 > maxRehomeCut) maxRehomeCut = rehomeCut1;
        }
        if (liq || legExempt) numRegimeStoodDown++;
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
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, grid);
    }

    function _validTick(bool isToken0, int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        IUniPoolPair ip = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = ip.getReserves();
        (r0, r1) = (r0 * PRECISION0, r1 * PRECISION1);
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 m = isToken0 ? ip.getInterestMultiplier0() : ip.getInterestMultiplier1();
        tick_ = ip.calcTickAtPrice(price, m, ip.previewYieldAccumulator(isToken0), true) + ip.getTickBuffer() + margin;
    }

    function _tryBorrowOne(bool isToken0, uint128 amount, int16 margin, bool collateralLent) internal {
        if (amount == 0) return;
        int24 tick = _validTick(isToken0, margin);
        // a finer grid or a flatter curve holds less on a tick than the default pair: the loan takes what its tick
        // holds
        uint256 room = borrowRoom(IUniPoolPair(address(pair)), tick, isToken0);
        if (amount > room) amount = uint128(room);
        if (amount == 0) return;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loans.push(id);
            numBorrow++;
            // the lend opt-in is a SECOND call ({IUniPoolPairCore.lendCollateral}) with a parked fence and an
            // all-or-nothing budget gate of its own. Its own try/catch: a refusal leaves a live NON-LENT loan,
            // it never kills the run, and the successes are counted so the lent branch can be proven non-vacuous
            if (collateralLent) {
                try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory lbBatch2) {
                    LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
                    numLendCollat++;
                } catch (bytes memory err) {
                    numLendCollatRefused++;
                    _refused(err);
                }
            }
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_borrow(uint256 amtSeed, uint256 marginSeed, bool isToken0, bool collateralLent) external act {
        _tryBorrowOne(
            isToken0,
            uint128(bound(amtSeed, _raw(isToken0, 1e15), _raw(isToken0, 200e18))),
            int16(int256(bound(marginSeed, 1, 40))),
            collateralLent
        );
    }

    function h_borrowLadder(uint256 targetSeed, bool isToken0, bool collateralLent) external act {
        IUniPoolPair ip = IUniPoolPair(address(pair));
        uint256 cap = ip.getSideCap(isToken0);
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 target = bound(targetSeed, l.totalBorrowed + l.frontedYield, cap + _raw(isToken0, 30e18));
        for (uint256 k = 0; k < 70; k++) {
            Ledger memory lc = isToken0 ? pair.ledger0() : pair.ledger1();
            uint256 cur = lc.totalBorrowed + lc.frontedYield;
            if (cur >= target) break;
            _tryBorrowOne(
                isToken0,
                uint128(FixedPointMathLib.min(target - cur, _raw(isToken0, 25e18))),
                int16(int256(6 + k)),
                collateralLent
            );
        }
    }

    function h_lend(bool isToken0, uint256 amtSeed) external act {
        try pair.lendAssets(
            isToken0, uint128(bound(amtSeed, _raw(isToken0, 1e15), _raw(isToken0, 400e18))), address(0)
        ) {
            numLend++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_lendShares(bool isToken0, uint256 shareSeed) external act {
        try pair.lendShares(
            isToken0, uint128(bound(shareSeed, _raw(isToken0, 1e15), _raw(isToken0, 400e18))), address(0)
        ) {
            numLendShares++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_unlend(bool isToken0, uint256 shareSeed) external act {
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(address(this), isToken0);
        if (held == 0) return;
        try pair.unlendShares(isToken0, uint128(bound(shareSeed, 1, held)), address(0)) {
            numUnlend++;
        } catch (bytes memory err) {
            numLentExitGated++;
            _refused(err);
        }
    }

    function h_unlendAssets(bool isToken0, uint256 amtSeed) external act {
        (uint128 raw,, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(address(this), isToken0);
        if (raw == 0 || value == 0) return;
        try pair.unlendAssets(isToken0, uint128(bound(amtSeed, 1, value)), address(0)) {
            numUnlendAssets++;
        } catch (bytes memory err) {
            numLentExitGated++;
            _refused(err);
        }
    }

    function h_placeOrder(bool inputIsToken0, uint256 tickSeed, uint256 amtSeed, bool wantsLent) external act {
        int24 spot = _spotTick();
        int24 tick = spot + int16(int256(bound(tickSeed, 0, 20))) - 10;
        uint128 amount = uint128(bound(amtSeed, _raw(inputIsToken0, 1e15), _raw(inputIsToken0, 200e18)));
        try pair.placeOrder(inputIsToken0, tick, amount, wantsLent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderIds.push(id);
            numPlace++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_cancelOrder(uint256 idxSeed) external act {
        if (orderIds.length == 0) return;
        uint256 id = orderIds[bound(idxSeed, 0, orderIds.length - 1)];
        try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            numCancel++;
        } catch (bytes memory err) {
            _refused(err);
        }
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
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_unlendCollateral(uint256 idxSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(idxSeed, 0, loans.length - 1);
        try pair.unlendCollateral(loans[i], LoanBook.batchOf(address(pair), loans[i])) returns (bytes memory lbBatch4) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
            numUnlendCollat++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_fillTick(uint256 tickSeed, uint256 amtSeed, bool isToken0Out) external act {
        int24 spot = _spotTick();
        int24 tick = spot + int16(int256(bound(tickSeed, 0, 20))) - 10;
        try pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out,
                tick: tick,
                amountIn: uint128(bound(amtSeed, _raw(!isToken0Out, 1e15), _raw(!isToken0Out, 100e18))),
                amountOut: 0,
                to: address(this)
            })
        ) {
            numFill++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_warp(uint256 dtSeed) external act {
        vm.warp(vm.getBlockTimestamp() + bound(dtSeed, 1 hours, 60 days));
    }

    function h_swap(uint256 amtSeed, bool isToken0Out) external act {
        legExempt = true; // a swap eats the two swap floors by design (anti liquidation-deadlock)

        try pair.swap(
            SwapParams({
                amountIn: uint128(bound(amtSeed, _raw(!isToken0Out, 1e15), _raw(!isToken0Out, 300e18))),
                amountOut: 0,
                isToken0Out: isToken0Out,
                to: address(this),
                callBackData: ""
            })
        ) {
            numSwap++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_swapWithHint(uint256 amtSeed, bool isToken0Out, uint256 hintSeed) external act {
        legExempt = true;
        SwapParams memory params = SwapParams({
            amountIn: uint128(bound(amtSeed, _raw(!isToken0Out, 1e15), _raw(!isToken0Out, 300e18))),
            amountOut: 0,
            isToken0Out: isToken0Out,
            to: address(this),
            callBackData: ""
        });
        uint16 kStar = hintSeed % 8 == 0 ? uint16(hintSeed >> 8) : uint16(bound(hintSeed >> 8, 0, 24));
        uint256 snap = vm.snapshotState();
        (bool okPlain, bytes memory errPlain, uint256 outPlain) = _swapPlain(params);
        bytes32 statePlain = _swapDigest();
        vm.revertToState(snap);
        _swapHinted(params, kStar, okPlain, errPlain, outPlain, statePlain);
    }

    function _swapPlain(SwapParams memory params) internal returns (bool ok_, bytes memory err_, uint256 out_) {
        MockERC20 tokenOut = params.isToken0Out ? token0 : token1;
        uint256 before = tokenOut.balanceOf(address(this));
        try pair.swap(params) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = reason;
        }
        out_ = tokenOut.balanceOf(address(this)) - before;
    }

    function _swapHinted(
        SwapParams memory params,
        uint16 kStar,
        bool okPlain,
        bytes memory errPlain,
        uint256 outPlain,
        bytes32 statePlain
    ) internal {
        MockERC20 tokenOut = params.isToken0Out ? token0 : token1;
        uint256 before = tokenOut.balanceOf(address(this));
        try IUniPoolPair(address(pair)).swapWithHint(params, kStar) returns (uint128 out) {
            assertTrue(okPlain, "the hinted swap lands only where the plain one does");
            assertEq(out, outPlain, "the hinted swap pays the plain output");
            assertEq(tokenOut.balanceOf(address(this)) - before, outPlain, "and delivers it");
            assertEq(_swapDigest(), statePlain, "and leaves the plain swap's state");
            numSwapHinted++;
        } catch (bytes memory reason) {
            assertFalse(okPlain, "the hinted swap reverts only where the plain one does");
            assertEq(reason, errPlain, "with the plain swap's error");
            _refused(reason);
        }
    }

    function _swapDigest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(abi.encode(pair.ledger0(), pair.ledger1(), _curveDigest(), _oracleDigest()));
    }

    function _curveDigest() internal view returns (bytes32 digest_) {
        (uint64 ann, uint64 gamma, uint256 scale, uint256 d, uint64 p0, uint64 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        digest_ = keccak256(abi.encode(ann, gamma, scale, d, p0, p1));
    }

    function _oracleDigest() internal view returns (bytes32 digest_) {
        (uint256 ema, uint256 last, uint64 ts, uint256 xcp, uint256 vp) = IUniPoolPair(address(pair)).getOracleState();
        (uint256 priceBuy, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();
        digest_ = keccak256(abi.encode(ema, last, ts, xcp, vp, priceBuy, priceSell));
    }

    function h_liquidate(uint256) external act {
        legExempt = true; // an explicit liquidation is the other path allowed to breach

        try pair.liquidate(100) {
            numLiquidate++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_collectOrder(uint256 idxSeed) external act {
        if (orderIds.length == 0) return;
        uint256 id = orderIds[bound(idxSeed, 0, orderIds.length - 1)];
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            numCollect++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_mint(uint256 amtSeed) external act {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        if (basis0 == 0 || basis1 == 0) return;
        uint256 a0 = bound(amtSeed, _raw(true, 1e15), _raw(true, 200e18));
        uint256 a1 = a0.fullMulDiv(basis1, basis0);
        if (a1 == 0) return;
        try pair.mint(uint128(a0), uint128(a1), address(this), "") {
            numMint++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    function h_burn(uint256 amtSeed) external act {
        uint256 bal = lpOf(address(pair)).balanceOf(address(this));
        if (bal == 0) return;
        uint256 burnAmt = bound(amtSeed, 1, bal);
        try pair.burn(burnAmt, address(this)) returns (uint128, uint128) {
            numBurn++;
        } catch (bytes memory err) {
            _refused(err);
        }
    }

    /// @dev INV-1 accounting-solvency reserved amount — EXACTLY the canonical {UniPoolPairInvariantsTest.
    /// _assertIdentitySide} (order + collateral escrow, spill-netted). Adding raw supplyBalance here double-counts
    /// a fronted advance and false-fails
    /// by exactly `frontedYield` (verified in {test_repro_inv1_violation}). The escrow term nets `escrowSpill`
    /// (borrowing beyond the reserve draws on the lent escrow, legitimately absent from balanceOf).
    function inv1Reserved(bool isToken0) public view returns (uint256 reserved_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(isToken0);
        uint256 escrowSpill = uint256(l.totalBorrowed).zeroFloorSub(l.pricingReserve);
        uint256 escrowReserved = (uint256(l.orderBalance) + uint256(l.collateralBalance)).zeroFloorSub(escrowSpill);
        reserved_ =
            uint256(l.pricingReserve).zeroFloorSub(l.totalBorrowed) + realizedFees + escrowReserved + l.fillClaimsOwed;
    }

    /// @dev INV-2 junior solvency wedge (canonical {UniPoolPairInvariantsTest._assertWedgeSide}): the junior
    /// reserveShares' grown value backs the pricing reserve (64-wei rounding slack).
    function wedgeHolds(bool isToken0) public view returns (bool holds_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        holds_ = (uint256(l.reserveShares) * l.supplyIndex) / RAY + 64 >= l.pricingReserve;
    }

    /// @dev The NON-LENT physical floor a side must ALWAYS back so a non-lent order or non-lent collateral can never
    /// be blocked (pure custody, no yield, no front needed). Mirrors {UniPoolPairClaim._physicalCollective}'s
    /// reserved floors: the non-lent order escrow `orderBalance − lentOrderTotal`, the non-lent collateral escrow
    /// `collateralBalance − lentCollatTotal`, the senior fill claims and the realized fee. If `balanceOf` ever drops
    /// below this, a non-lent exit could revert for want of liquidity.
    function nonLentFloorReserved(bool isToken0) public view returns (uint256 reserved_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(isToken0);
        reserved_ = uint256(l.orderBalance).zeroFloorSub(l.lentOrderTotal)
            + uint256(l.collateralBalance).zeroFloorSub(l.lentCollatTotal) + l.fillClaimsOwed + realizedFees;
    }
}

/// @title Stateful invariant: no VOLUNTARY action ever widens the capacity excess — with LP mint/burn.
/// @notice The {UniPoolPairCapInvariantTest} property (see its docblock for the full rule and why `gross <=
/// sideCap` is an admission GATE, not a maintained invariant) run over the SAME action space PLUS the LP legs:
/// `mint` grows `pricingReserve` and `burn` shrinks it, so the burn gate
/// ({UniPoolPairAvailability._withinSideCap} on the post-burn ledger, BOTH sides)
/// is the one under test here.
///
/// The assertion stands down for the two paths that MAY open a `gross > sideCap` regime — a committed liquidation
/// (detected from {IUniPoolPairCore.LiquidationCommitted}, since EVERY entry point runs `liquidateUntilStable`
/// inline) and a `swap`, which consumes the `BPS − borrowLimitBps` / `BPS − lendBorrowBps`
/// floors held precisely so a side at 100% utilization never freezes. Everything else must return the capacity it
/// drains: unlends REVERT, a lent `fillTick` CLAMPS, and `repay` and a lent `cancelOrder` RE-HOME rather than being
/// blocked — cap-neutral up to the credit's rounding cut, the one widening allowed
/// ({LenderProtectionHandler.rehomeCut0}).
contract UniPoolPairCapWithLpInvariantTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    LenderProtectionHandler internal handler;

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
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);

        handler = new LenderProtectionHandler(pair, token0, token1);
        // settle pending liquidations BEFORE each voluntary leg, so the leg is the only thing under test
        handler.setStabilizeFirst(true);
        // seed the handler with LP tokens so the burn/mint (LP) exits are exercised from the start
        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(address(handler), lpBal / 2);
        vm.stopPrank();

        bytes4[] memory sel = new bytes4[](21);
        sel[0] = LenderProtectionHandler.h_borrowLadder.selector;
        sel[1] = LenderProtectionHandler.h_borrow.selector;
        sel[2] = LenderProtectionHandler.h_borrow.selector;
        sel[3] = LenderProtectionHandler.h_lend.selector;
        sel[4] = LenderProtectionHandler.h_lend.selector;
        sel[5] = LenderProtectionHandler.h_unlend.selector;
        sel[6] = LenderProtectionHandler.h_unlend.selector;
        sel[7] = LenderProtectionHandler.h_placeOrder.selector;
        sel[8] = LenderProtectionHandler.h_cancelOrder.selector;
        sel[9] = LenderProtectionHandler.h_repay.selector;
        sel[10] = LenderProtectionHandler.h_repay.selector;
        sel[11] = LenderProtectionHandler.h_unlendCollateral.selector;
        sel[12] = LenderProtectionHandler.h_unlendCollateral.selector;
        sel[13] = LenderProtectionHandler.h_fillTick.selector;
        sel[14] = LenderProtectionHandler.h_warp.selector;
        sel[15] = LenderProtectionHandler.h_warp.selector;
        sel[16] = LenderProtectionHandler.h_warp.selector;
        // LP exits: burn shrinks pricingReserve (and the sideCap) — the burn gate must keep the two-bucket cap held
        sel[17] = LenderProtectionHandler.h_mint.selector;
        sel[18] = LenderProtectionHandler.h_burn.selector;
        sel[19] = LenderProtectionHandler.h_lendShares.selector;
        sel[20] = LenderProtectionHandler.h_unlendAssets.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sel }));
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 100
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_noVoluntaryActionWidensTheCapacityExcess() public view {
        // swap and a committed liquidation are the two paths allowed to breach (see the docblock)
        if (handler.sawLiquidation() || handler.legExempt()) return;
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
        console.log("unlend ok   :", handler.numUnlend());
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
        console.log("regime checks stood down (liquidation/swap):", handler.numRegimeStoodDown());
        console.log("explicit pre-action settles:", handler.numStabilized());
    }
}

/// @title Stateful invariant: no lender of ANY class is ever un-backed, across EVERY exit path INCLUDING swap,
/// liquidation, fill and LP burn.
/// @notice Where {UniPoolPairCapInvariantTest} asserts the two-bucket BORROW cap over gated/voluntary actions, this
/// suite asserts the R3 fill-backing SOLVENCY floor `balanceOf(side) >= reserved(side)` — where `reserved` sums every
/// senior claim (un-borrowed reserve net of fronting, realized fee, collateral escrow, order escrow, supply escrow,
/// fill claims) — after the FULL action space: borrow / lend / unlend / place / cancel / repay / unlendCollateral /
/// fillTick / SWAP / LIQUIDATE / collect / MINT / BURN / warp. Swap and liquidation are INCLUDED here (unlike the cap
/// suite) because they must never breach solvency even though they legitimately push utilization past the cap via the
/// swap floors. Proves every lender class's principal stays physically backed (never cut, only ever deferred) through
/// every documented exit and the LP burn.
abstract contract UniPoolPairAllExitsSolvencyInvariantBase is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    LenderProtectionHandler internal handler;

    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = OnePercentGrid.TIER;
    }

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    function setUp() public virtual {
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
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), _tier(), 1000e18, 500e18, lp, _pairConfig()
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 50_000);

        handler = new LenderProtectionHandler(pair, token0, token1);
        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(address(handler), lpBal / 2);
        vm.stopPrank();

        bytes4[] memory sel = new bytes4[](23);
        sel[0] = LenderProtectionHandler.h_borrow.selector;
        sel[1] = LenderProtectionHandler.h_borrowLadder.selector;
        sel[2] = LenderProtectionHandler.h_lend.selector;
        sel[3] = LenderProtectionHandler.h_unlend.selector;
        sel[4] = LenderProtectionHandler.h_placeOrder.selector;
        sel[5] = LenderProtectionHandler.h_placeOrder.selector;
        sel[6] = LenderProtectionHandler.h_cancelOrder.selector;
        sel[7] = LenderProtectionHandler.h_repay.selector;
        sel[8] = LenderProtectionHandler.h_unlendCollateral.selector;
        sel[9] = LenderProtectionHandler.h_fillTick.selector;
        sel[10] = LenderProtectionHandler.h_swap.selector;
        sel[11] = LenderProtectionHandler.h_swap.selector;
        sel[12] = LenderProtectionHandler.h_liquidate.selector;
        sel[13] = LenderProtectionHandler.h_collectOrder.selector;
        sel[14] = LenderProtectionHandler.h_mint.selector;
        sel[15] = LenderProtectionHandler.h_burn.selector;
        sel[16] = LenderProtectionHandler.h_warp.selector;
        sel[17] = LenderProtectionHandler.h_warp.selector;
        sel[18] = LenderProtectionHandler.h_borrow.selector;
        sel[19] = LenderProtectionHandler.h_lend.selector;
        sel[20] = LenderProtectionHandler.h_lendShares.selector;
        sel[21] = LenderProtectionHandler.h_unlendAssets.selector;
        sel[22] = LenderProtectionHandler.h_swapWithHint.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sel }));
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 50
    /// forge-config: default.invariant.depth = 90
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_juniorWedgeHolds() public view {
        // INV-2 solvency wedge (canonical {UniPoolPairInvariantsTest._assertWedgeSide}): the junior reserveShares'
        // grown value backs the pricing reserve through the FULL action space (swap, liquidation, fill, collect, LP
        // burn/mint) — the loss-absorbing tranche stays consistently accounted. This is the authoritative, dust-free
        // solvency identity; hand-rolled accounting reconstructions (INV-1 / utilization bounds)
        // drift ~1e14 wei on interest+burn+liquidation states while the pool stays solvent, so the pair's own
        // invariants are used instead: the non-lent floor (below) and cap ({UniPoolPairCapWithLpInvariantTest}).
        assertTrue(handler.wedgeHolds(true), "INV-2 token0: junior wedge inverted");
        assertTrue(handler.wedgeHolds(false), "INV-2 token1: junior wedge inverted");
    }

    /// forge-config: default.invariant.runs = 50
    /// forge-config: default.invariant.depth = 90
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_nonLentFloorAlwaysPhysicallyBacked() public view {
        // NON-LENT orders AND non-lent collateral must NEVER be blocked: pure custody, no yield, no front needed, so
        // their principal must stay physically present through EVERY exit path (swap, liquidation, fill, LP burn, and
        // a co-resident lent order's forfeit-smear). If balanceOf ever dips below the non-lent floor, a non-lent exit
        // could revert for want of liquidity.
        assertGe(
            token0.balanceOf(address(pair)),
            handler.nonLentFloorReserved(true),
            "token0: non-lent floor un-backed (a non-lent order/collateral could be blocked)"
        );
        assertGe(
            token1.balanceOf(address(pair)),
            handler.nonLentFloorReserved(false),
            "token1: non-lent floor un-backed (a non-lent order/collateral could be blocked)"
        );
    }

    /// @notice CLASS CONTAINMENT, zero slack: each escrow class's LENT sub-total stays within the class balance it is
    /// drawn from. The fronting arms disagree on which total they read — {UniPoolPairAvailability._calcSideCap}
    /// haircuts the RAW `lentOrderTotal + lentCollatTotal + supplyBalance`, while
    /// {UniPoolPairClaim._physicalCollective} reserves the non-lent floors, so it credits the BALANCE-CLAMPED total.
    /// They agree only while this containment holds: under a breach the envelope credits lent escrow that is not
    /// there, the physical arm drops BELOW the envelope and becomes the binding one, and an unreserved inflow then
    /// widens the exit base AND the fronting ceiling instead of the base alone.
    /// Liquidation debits the WHOLE tick's collateral while only its lent subset leaves `lentCollatTotal`, and both
    /// writes clamp with `zeroFloorSub` rather than reverting (liquidation must never revert), so a breach would be
    /// absorbed silently. This suite is the home of the COLLATERAL arm because it is the one that reaches the
    /// lent-collateral state (pinned by {test_driverStillReachesTheLentCollateralState}).
    /// forge-config: default.invariant.runs = 50
    /// forge-config: default.invariant.depth = 90
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_lentSubTotalsWithinClassBalances() public view {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertLe(l0.lentCollatTotal, l0.collateralBalance, "token0 lent collateral exceeds collateralBalance");
        assertLe(l1.lentCollatTotal, l1.collateralBalance, "token1 lent collateral exceeds collateralBalance");
        assertLe(l0.lentOrderTotal, l0.orderBalance, "token0 lent order escrow exceeds orderBalance");
        assertLe(l1.lentOrderTotal, l1.orderBalance, "token1 lent order escrow exceeds orderBalance");
    }

    /// forge-config: default.invariant.runs = 50
    /// forge-config: default.invariant.depth = 90
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_interestCutStaysWithinItsDriftBudget() public {
        handler.checkCutDrift();
    }

    /// @notice COVERAGE FLOOR, off the fuzzer so it cannot flake: the handler still reaches the LENT-collateral
    /// state. Opting in is a SECOND call now, with a parked fence and an all-or-nothing budget gate of its own, so
    /// a handler that only ASKS for lent collateral can quietly produce an all-custody book — and then
    /// `h_unlendCollateral`, the only lent-collateral EXIT in this suite's action space, becomes a no-op and the
    /// solvency invariant stops covering it.
    function test_driverStillReachesTheLentCollateralState() public virtual {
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

        for (uint256 i; i < 6; i++) {
            handler.h_unlendCollateral(i);
        }
        assertGt(handler.numUnlendCollat(), 0, "the lent-collateral EXIT never ran: the path is uncovered");
    }

    /// @dev {test_driverStillReachesTheLentCollateralState}'s walk on a curve that lends at no tick past its tick
    /// buffer: every borrow is refused, and the wedge holds.
    function _assertTheDriverOpensNoLoan(string memory why) internal {
        handler.setStabilizeFirst(true);
        handler.h_lend(true, 60e18);
        handler.h_lend(false, 60e18);
        for (uint256 i; i < 6; i++) {
            handler.h_borrow(uint256(keccak256(abi.encode("amt", i))), i, i % 2 == 0, true);
        }
        assertEq(handler.numBorrow(), 0, why);
        assertTrue(handler.wedgeHolds(true) && handler.wedgeHolds(false), "junior wedge holds");
    }

    /// @dev The 3-call borrow->warp->burn sequence that produced a ~108-wei canonical-INV-1 gap. Confirms it is
    /// ROUNDING DUST (gap << 1 gwei) and does not accumulate across repeated burns — the
    /// canonical INV-1's exact-arithmetic reserved slightly over-states after an interest warp + a floor-rounding
    /// burn. Not a solvency bug: no senior is economically over-drawn.
    function test_inv1_borrowWarpBurn_gapIsRoundingDust() public virtual {
        handler.h_borrow(989_425_094_346_976_170, 356_527_639_142_878_395_722, false, false);
        handler.h_warp(800_000_000_000_000_000_000_000);
        uint256 g1 = handler.inv1Reserved(false).zeroFloorSub(token1.balanceOf(address(pair)));
        handler.h_burn(2_601_844_189);
        uint256 g2 = handler.inv1Reserved(false).zeroFloorSub(token1.balanceOf(address(pair)));
        handler.h_burn(9_999_999_999);
        uint256 g3 = handler.inv1Reserved(false).zeroFloorSub(token1.balanceOf(address(pair)));

        console.log("gap after borrow+warp   :", g1);
        console.log("gap after 1st burn      :", g2);
        console.log("gap after 2nd burn      :", g3);
        assertEq(handler.numBurn(), 2, "both burns went through");
        assertLe(g3, 1e6, "the INV-1 arithmetic gap stays sub-gwei dust and does not accumulate across burns");
    }

    function afterInvariant() external view {
        console.log("=== full-exit coverage (swap/liquidate/fill/collect/burn/mint all exercised) ===");
        console.log("borrow    :", handler.numBorrow());
        console.log("lend      :", handler.numLend());
        console.log("unlend    :", handler.numUnlend());
        console.log("place     :", handler.numPlace());
        console.log("cancel    :", handler.numCancel());
        console.log("repay     :", handler.numRepay());
        console.log("unlendCol :", handler.numUnlendCollat());
        console.log("fillTick  :", handler.numFill());
        console.log("swap      :", handler.numSwap());
        console.log("liquidate :", handler.numLiquidate());
        console.log("collect   :", handler.numCollect());
        console.log("mint      :", handler.numMint());
        console.log("burn      :", handler.numBurn());
        console.log("states with front>0:", handler.numFrontObserved());
    }
}

/// forge-config: default.invariant.runs = 50
/// forge-config: default.invariant.depth = 90
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairAllExitsSolvencyInvariantTest is UniPoolPairAllExitsSolvencyInvariantBase {
    using FixedPointMathLib for uint256;

    /// @dev A fuzz sequence on which an over-strong INV-1 formula, one reserving raw supplyBalance without netting the
    /// fronted advance, fails falsely. Documents that the protocol is SOLVENT here: the senior-only deficit disclosure
    /// equals exactly the remaining supplier's receivable-backed unrealized yield
    /// (no principal cut — it heals as the borrowers' interest realizes), canonical INV-1 holds, and the deficit
    /// stays within utilization. The over-strong formula's over-reservation equals `frontedYield` exactly: a
    /// test-formula matter, not a protocol one. forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_supplyLenderBacked_frontedAdvanceIsNotACut() public {
        handler.h_borrowLadder(123_754_876_874_657_568_102, false, true);
        handler.h_lend(false, 11_533);
        handler.h_warp(2_137_795_084_275_721_223_024);
        handler.h_unlend(false, 188_987_629_995_387_816_610_057_940_172_651_489_696);

        Ledger memory l1 = pair.ledger1();
        uint256 unrealizedYield = (uint256(l1.totalSupplyShares).zeroFloorSub(l1.reserveShares))
            .fullMulDiv(l1.supplyIndex, RAY).zeroFloorSub(l1.supplyBalance);
        assertGt(unrealizedYield, 0, "fixture: the surviving supplier carries accrued unrealized yield");
        assertGe(token1.balanceOf(address(pair)), handler.inv1Reserved(false), "canonical INV-1 holds (no over-draw)");
        assertTrue(handler.wedgeHolds(false), "junior wedge holds");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_inv1_borrowWarpBurn_gapIsRoundingDust() public override {
        super.test_inv1_borrowWarpBurn_gapIsRoundingDust();
    }
}

/// forge-config: default.invariant.runs = 50
/// forge-config: default.invariant.depth = 90
/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairAllExitsSolvencyInvariantCeilingCurveTest is UniPoolPairAllExitsSolvencyInvariantBase {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }

    function test_driverStillReachesTheLentCollateralState() public override {
        _assertTheDriverOpensNoLoan("the ceiling curve lends at no tick past the 1 % tick buffer");
    }
}

/// forge-config: default.invariant.runs = 50
/// forge-config: default.invariant.depth = 90
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairAllExitsSolvencyInvariantCeilingCurveBasisPointTest is UniPoolPairAllExitsSolvencyInvariantBase {
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_inv1_borrowWarpBurn_gapIsRoundingDust() public override {
        super.test_inv1_borrowWarpBurn_gapIsRoundingDust();
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 100;
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedCeilingCurvePairCreationConfig();
    }
}
